"""Android TV Discord linking: the server side of the OAuth2 device flow.

Discord is replaced by a scripted fake at the HTTP boundary. What is checked is
what the TV may see (never the device_code), the polling discipline, the
allowlist and fixed scope, per-account isolation, and that tokens are handed
over once and never logged.
"""
import json
import logging

import pytest
from fastapi.testclient import TestClient

import Dashboard.Server as server
import Dashboard.discord_device as device

APP_ID = '1555902211140231211'
DEVICE_CODE = 'device-code-must-stay-on-the-server-1234567'


class FakeResponse:
    def __init__(self, status, payload, headers=None):
        self.status_code = status
        self._payload = payload
        self.headers = headers or {}

    def json(self):
        if isinstance(self._payload, Exception):
            raise self._payload
        return self._payload


class FakeDiscord:
    """Scripted /oauth2/device/authorize and /oauth2/token."""

    def __init__(self):
        self.calls = []
        self.authorize = [FakeResponse(200, self.code())]
        self.token = []

    @staticmethod
    def code(**overrides):
        payload = {
            'device_code': DEVICE_CODE,
            'user_code': 'ABCD1234',
            'verification_uri': 'https://discord.com/activate',
            'verification_uri_complete': 'https://discord.com/activate?user_code=ABCD1234',
            'expires_in': 300,
            'interval': 5,
        }
        payload.update(overrides)
        return payload

    def post(self, url, data=None, timeout=None, headers=None):
        self.calls.append((url, dict(data or {}), dict(headers or {})))
        queue = self.authorize if url.endswith('/oauth2/device/authorize') else self.token
        if not queue:
            raise AssertionError('unexpected Discord call: ' + url)
        item = queue.pop(0)
        if isinstance(item, Exception):
            raise item
        return item


def pending():
    return FakeResponse(400, {'error': 'authorization_pending'})


def approved():
    return FakeResponse(200, {'access_token': 'access-secret', 'token_type': 'Bearer',
                              'expires_in': 604800, 'refresh_token': 'refresh-secret',
                              'scope': 'openid sdk.social_layer_presence'})


@pytest.fixture
def clock(monkeypatch):
    now = [1000.0]
    monkeypatch.setattr(device, '_now', lambda: now[0])
    return now


@pytest.fixture
def discord(monkeypatch):
    fake = FakeDiscord()
    monkeypatch.setattr(device.requests, 'post', fake.post)
    return fake


@pytest.fixture
def config(tmp_path, monkeypatch):
    current = {'dashboard': {'user_control': {
        'enabled': True, 'allow_register': False, 'default_user': []}}}
    path = tmp_path / 'userdata.json'
    monkeypatch.setattr(server, 'userdata_path', str(path))
    monkeypatch.setattr(server.Config, 'read_settings', lambda *a, **k: current)
    monkeypatch.setattr(server, '_get_current_settings', lambda: current)
    users = [
        {'username': name, 'password_hash': server._hash_password(name + 'pw123'),
         'token': name + '-session', 'videotimes': {}, 'role': 'user'}
        for name in ('alice', 'bob')
    ]
    path.write_text(json.dumps({'users': users}), encoding='utf-8')
    # Fresh backend state for every test (the module keeps it per process).
    server.discord_device.sessions.clear()
    server.discord_device.started.clear()
    server.discord_device.starting.clear()
    return current


def client_for(user=None):
    client = TestClient(server.app)
    if user:
        client.cookies.set('token', user + '-session')
    return client


def start(client, application_id=APP_ID):
    return client.post('/discord/device/start', json={'application_id': application_id})


def test_start_returns_the_user_code_but_never_the_device_code(config, discord, clock):
    result = start(client_for('alice'))
    assert result.status_code == 200
    assert result.headers['cache-control'] == 'no-store'
    body = result.json()
    assert set(body) == {'id', 'user_code', 'verification_uri',
                         'verification_uri_complete', 'expires_in', 'interval'}
    assert body['user_code'] == 'ABCD1234'
    assert body['verification_uri_complete'].startswith('https://discord.com/activate')
    assert DEVICE_CODE not in result.text
    # Public client: client_id in the body, fixed presence scope, no secret.
    url, data, headers = discord.calls[0]
    assert url == 'https://discord.com/api/v10/oauth2/device/authorize'
    assert data == {'client_id': APP_ID, 'scope': 'openid sdk.social_layer_presence'}
    assert 'client_secret' not in data and 'Authorization' not in headers


def test_login_is_required_when_accounts_are_enabled(config, discord, clock):
    result = start(client_for())
    assert result.status_code == 401
    assert discord.calls == []


def test_open_servers_work_without_login(config, discord, clock):
    config['dashboard']['user_control']['enabled'] = False
    assert start(client_for()).status_code == 200


def test_only_allowlisted_application_ids(config, discord, clock):
    assert start(client_for('alice'), '1234').status_code == 400
    result = start(client_for('alice'), '999999999999999999')
    assert result.status_code == 403
    assert 'dashboard.discord_social_sdk.application_ids' in result.json()['message']
    assert discord.calls == []
    config['dashboard']['discord_social_sdk'] = {'application_ids': ['999999999999999999']}
    assert start(client_for('alice'), '999999999999999999').status_code == 200
    assert start(client_for('bob'), APP_ID).status_code == 403
    config['dashboard']['discord_social_sdk'] = {'application_ids': []}
    assert start(client_for('bob'), APP_ID).status_code == 403


def test_start_cooldown_and_replacement(config, discord, clock):
    alice = client_for('alice')
    first = start(alice).json()['id']
    again = start(alice)
    assert again.status_code == 429
    assert int(again.headers['retry-after']) >= 1
    clock[0] += device.START_COOLDOWN
    discord.authorize.append(FakeResponse(200, discord.code(user_code='WXYZ9876')))
    second = start(alice).json()['id']
    assert first != second
    # The replaced link is gone; the new one is alive.
    assert alice.post('/discord/device/poll', json={'id': first}).json() == {'status': 'expired'}
    assert alice.post('/discord/device/poll', json={'id': second}).json()['status'] == 'pending'


def test_poll_waits_for_the_interval_then_hands_tokens_over_once(config, discord, clock, caplog):
    caplog.set_level(logging.DEBUG)
    alice = client_for('alice')
    sid = start(alice).json()['id']
    # Before the interval nothing is sent to Discord.
    early = alice.post('/discord/device/poll', json={'id': sid}).json()
    assert early['status'] == 'pending' and early['interval'] == 5
    assert len(discord.calls) == 1
    clock[0] += 5
    discord.token.append(pending())
    assert alice.post('/discord/device/poll', json={'id': sid}).json()['status'] == 'pending'
    url, data, headers = discord.calls[-1]
    assert url == 'https://discord.com/api/v10/oauth2/token'
    assert data == {'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
                    'device_code': DEVICE_CODE, 'client_id': APP_ID}
    assert 'Authorization' not in headers
    # Polled too soon after that: answered locally.
    assert alice.post('/discord/device/poll', json={'id': sid}).json()['status'] == 'pending'
    assert len(discord.calls) == 2
    clock[0] += 5
    discord.token.append(approved())
    result = alice.post('/discord/device/poll', json={'id': sid})
    assert result.headers['cache-control'] == 'no-store'
    assert result.json() == {'status': 'approved', 'access_token': 'access-secret',
                             'refresh_token': 'refresh-secret', 'expires_in': 604800,
                             'scope': 'openid sdk.social_layer_presence'}
    # Exactly once: the session is gone and the server keeps nothing.
    assert alice.post('/discord/device/poll', json={'id': sid}).json() == {'status': 'expired'}
    assert server.discord_device.sessions == {}
    for secret in ('access-secret', 'refresh-secret', DEVICE_CODE):
        assert secret not in caplog.text


def test_slow_down_and_rate_limits_stretch_the_interval(config, discord, clock):
    alice = client_for('alice')
    sid = start(alice).json()['id']
    clock[0] += 5
    discord.token.append(FakeResponse(400, {'error': 'slow_down'}))
    assert alice.post('/discord/device/poll', json={'id': sid}).json()['interval'] == 10
    clock[0] += 9
    alice.post('/discord/device/poll', json={'id': sid})
    assert len(discord.calls) == 2
    clock[0] += 1
    discord.token.append(FakeResponse(429, {'retry_after': 30}, {'Retry-After': '30'}))
    alice.post('/discord/device/poll', json={'id': sid})
    assert len(discord.calls) == 3
    clock[0] += 29
    alice.post('/discord/device/poll', json={'id': sid})
    assert len(discord.calls) == 3
    clock[0] += 1
    discord.token.append(OSError('network down'))
    assert alice.post('/discord/device/poll', json={'id': sid}).json()['status'] == 'pending'
    clock[0] += 10
    discord.token.append(FakeResponse(503, ValueError('not json')))
    assert alice.post('/discord/device/poll', json={'id': sid}).json()['status'] == 'pending'


@pytest.mark.parametrize('error,status', [('expired_token', 'expired'),
                                          ('invalid_grant', 'expired'),
                                          ('access_denied', 'denied')])
def test_terminal_answers_end_the_session(config, discord, clock, error, status):
    alice = client_for('alice')
    sid = start(alice).json()['id']
    clock[0] += 5
    discord.token.append(FakeResponse(400, {'error': error}))
    assert alice.post('/discord/device/poll', json={'id': sid}).json() == {'status': status}
    assert server.discord_device.sessions == {}


def test_unexpected_discord_errors_fail_without_leaking_bodies(config, discord, clock):
    alice = client_for('alice')
    sid = start(alice).json()['id']
    clock[0] += 5
    discord.token.append(FakeResponse(401, {'error': 'invalid_client',
                                            'error_description': 'secret detail'}))
    result = alice.post('/discord/device/poll', json={'id': sid})
    # A terminal answer is a 200 with a status: to the TV, 5xx always means "retry".
    assert result.status_code == 200
    assert result.json() == {'status': 'failed', 'discord_error': 'invalid_client'}
    assert 'secret detail' not in result.text
    assert server.discord_device.sessions == {}


def test_code_expires_locally(config, discord, clock):
    alice = client_for('alice')
    sid = start(alice).json()['id']
    clock[0] += 300
    assert alice.post('/discord/device/poll', json={'id': sid}).json() == {'status': 'expired'}
    assert len(discord.calls) == 1


def test_another_account_cannot_poll_or_cancel(config, discord, clock):
    sid = start(client_for('alice')).json()['id']
    bob = client_for('bob')
    clock[0] += 5
    assert bob.post('/discord/device/poll', json={'id': sid}).json() == {'status': 'expired'}
    bob.post('/discord/device/cancel', json={'id': sid})
    assert sid in server.discord_device.sessions
    assert len(discord.calls) == 1


def test_cancel_forgets_the_code(config, discord, clock):
    alice = client_for('alice')
    sid = start(alice).json()['id']
    assert alice.post('/discord/device/cancel', json={'id': sid}).json() == {'status': 'cancelled'}
    assert server.discord_device.sessions == {}


@pytest.mark.parametrize('payload', [
    {'user_code': 'bad code!'},
    {'verification_uri': 'https://evil.example/activate'},
    {'verification_uri': None},
    {'expires_in': 0},
    {'expires_in': '300'},
    {'device_code': ''},
])
def test_malformed_discord_answers_are_rejected(config, discord, clock, payload):
    discord.authorize = [FakeResponse(200, discord.code(**payload))]
    result = start(client_for('alice'))
    assert result.status_code == 502
    assert server.discord_device.sessions == {}


def test_optional_fields_fall_back_and_limits_are_clamped(config, discord, clock):
    payload = discord.code(expires_in=7200, interval=600)
    del payload['verification_uri_complete']
    discord.authorize = [FakeResponse(200, payload)]
    body = start(client_for('alice')).json()
    assert body['verification_uri_complete'] == 'https://discord.com/activate?user_code=ABCD1234'
    assert body['expires_in'] == device.MAX_LIFETIME
    assert body['interval'] == device.MAX_INTERVAL
    payload = discord.code(verification_uri_complete='https://evil.example/x')
    payload.pop('interval')
    discord.authorize = [FakeResponse(200, payload)]
    body = start(client_for('bob')).json()
    assert body['verification_uri_complete'] == 'https://discord.com/activate?user_code=ABCD1234'
    assert body['interval'] == 5


def test_a_start_in_flight_blocks_a_second_one(config, discord, clock, monkeypatch):
    server.discord_device.starting.add('user:alice')
    clock[0] += 60
    result = start(client_for('alice'))
    assert result.status_code == 429
    assert discord.calls == []
    # In-flight starts count against the server-wide cap too.
    monkeypatch.setattr(device, 'MAX_SESSIONS', 1)
    assert start(client_for('bob')).status_code == 503
    server.discord_device.starting.clear()


def test_discord_rejection_and_outage_on_start(config, discord, clock):
    discord.authorize = [FakeResponse(400, {'error': 'invalid_scope'})]
    result = start(client_for('alice'))
    assert result.status_code == 502
    assert result.json()['discord_error'] == 'invalid_scope'
    discord.authorize = [OSError('offline')]
    result = start(client_for('bob'))
    assert result.status_code == 502
    assert result.json()['error'] == 'discord_unavailable'
    clock[0] += device.START_COOLDOWN
    discord.authorize = [FakeResponse(429, {'retry_after': 12})]
    result = start(client_for('bob'))
    assert result.status_code == 503
    assert result.headers['retry-after'] == '12'
    # Failed starts never leave the owner stuck as "in flight".
    assert server.discord_device.starting == set()
    clock[0] += device.START_COOLDOWN
    discord.authorize = [FakeResponse(200, discord.code())]
    assert start(client_for('bob')).status_code == 200


def test_malformed_tokens_are_not_forwarded(config, discord, clock):
    alice = client_for('alice')
    sid = start(alice).json()['id']
    clock[0] += 5
    discord.token.append(FakeResponse(200, {'access_token': 'a', 'token_type': 'mac'}))
    assert alice.post('/discord/device/poll', json={'id': sid}).json() == {'status': 'failed'}
    assert server.discord_device.sessions == {}


def test_request_validation(config, discord, clock):
    alice = client_for('alice')
    assert alice.post('/discord/device/poll', json={'id': '../x'}).status_code == 400
    # A cross-site form can only send text/plain (no preflight): refused unread.
    plain = alice.post('/discord/device/start', content=json.dumps({'application_id': APP_ID}),
                       headers={'Content-Type': 'text/plain'})
    assert plain.status_code == 415
    assert discord.calls == []
    assert alice.post('/discord/device/poll', content=b'[1]',
                      headers={'Content-Type': 'application/json'}).status_code == 400
    assert alice.post('/discord/device/start', content=b'x' * (device.MAX_BODY + 1),
                      headers={'Content-Type': 'application/json'}).status_code == 413
    assert alice.get('/discord/device/start').status_code == 405


def test_session_cap(config, discord, clock, monkeypatch):
    config['dashboard']['user_control']['enabled'] = False
    monkeypatch.setattr(device, 'MAX_SESSIONS', 1)
    discord.authorize.append(FakeResponse(200, discord.code()))
    assert start(TestClient(server.app, client=('10.0.0.1', 1))).status_code == 200
    result = start(TestClient(server.app, client=('10.0.0.2', 1)))
    assert result.status_code == 503


def test_config_default_and_upgrade(tmp_path, monkeypatch):
    import Config
    from pathlib import Path
    path = tmp_path / 'config.json'
    monkeypatch.setattr(Config, 'working_dir', str(tmp_path))
    monkeypatch.setattr(Config, 'config_path', str(path))
    monkeypatch.setattr(Config, 'logs_dir', str(tmp_path / 'logs'))
    monkeypatch.setattr(Config, 'sanitize_ja3', lambda value: value)
    (tmp_path / 'Dashboard').mkdir()
    expected = {'application_ids': [APP_ID]}
    assert Config.read_settings()['dashboard']['discord_social_sdk'] == expected
    sample = Path(__file__).resolve().parents[1] / 'config-sample.json'
    settings = json.loads(sample.read_text(encoding='utf-8'))
    assert settings['dashboard']['discord_social_sdk'] == expected
    assert settings['config_version'] == Config.latest_config_version
    settings['config_version'] = 18.5
    settings['dashboard'].pop('discord_social_sdk')
    path.write_text(json.dumps(settings), encoding='utf-8')
    assert Config.read_settings()['dashboard']['discord_social_sdk'] == expected
    custom = {'application_ids': ['999999999999999999']}
    settings['dashboard']['discord_social_sdk'] = custom
    path.write_text(json.dumps(settings), encoding='utf-8')
    assert Config.read_settings()['dashboard']['discord_social_sdk'] == custom
