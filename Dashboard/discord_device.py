"""Discord account linking for Android TV: the OAuth2 device authorization grant.

Phones link Discord with the Social SDK's Client::Authorize, which needs a
browser or the Discord app. Android TV has neither, so the TV app follows
Discord's "Account Linking on Consoles" guide and this server does the Discord
side of it:

1. POST /discord/device/start - the server asks Discord for a device code
   (POST /oauth2/device/authorize) and answers with the user code and the
   discord.com/activate links only. The device_code never leaves the server.
2. The TV shows the user code and a QR code; the user approves on a phone.
3. POST /discord/device/poll - the server exchanges the device code at
   Discord's pace (interval, slow_down, Retry-After). The approved tokens are
   handed to the TV exactly once and then forgotten: nothing is persisted,
   logged or kept in memory after that response.
4. The TV passes the access token to the Social SDK (UpdateToken + Connect)
   and refreshes it itself afterwards, the same as on phones.

The Discord application is a public client - the phone flow already requires
that - so no client secret exists anywhere in this flow. Only the application
IDs listed in dashboard.discord_social_sdk.application_ids are accepted and the
scope is fixed to the SDK's presence scopes. State is process local: run the
Dashboard with one ASGI worker.
"""
import re
import secrets
import threading
import time
from urllib.parse import quote

import requests
from fastapi import Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

API = 'https://discord.com/api/v10'
# discordpp::Client::GetDefaultPresenceScopes(): never activities.write or more.
SCOPE = 'openid sdk.social_layer_presence'
DEVICE_GRANT = 'urn:ietf:params:oauth:grant-type:device_code'
DEFAULT_APPLICATION_IDS = ('1555902211140231211',)
MAX_SESSIONS = 64
START_COOLDOWN = 5
MAX_BODY = 4 * 1024
MAX_INTERVAL = 60
MAX_LIFETIME = 1800
SNOWFLAKE = re.compile(r'^[0-9]{15,20}$')
SESSION_ID = re.compile(r'^[A-Za-z0-9_-]{32,64}$')
USER_CODE = re.compile(r'^[A-Za-z0-9-]{4,32}$')
ERROR_CODE = re.compile(r'^[a-z_]{1,64}$')
NO_STORE = {'Cache-Control': 'no-store', 'Pragma': 'no-cache'}


class DeviceError(Exception):
    def __init__(self, status, error, message, retry_after=0):
        super().__init__(error)
        self.status, self.error, self.message = status, error, message
        self.retry_after = retry_after


def _response(data, status=200):
    return JSONResponse(data, status_code=status, headers=NO_STORE)


def _now():
    return time.monotonic()


def _discord_url(value):
    return (isinstance(value, str) and len(value) <= 512
            and re.fullmatch(r'https://discord\.com/[^\s]*', value) is not None)


def _retry_after(response, payload):
    for value in (response.headers.get('Retry-After'), payload.get('retry_after')):
        try:
            seconds = float(value)
        except (TypeError, ValueError):
            continue
        if 0 <= seconds <= 3600:
            return seconds
    return 0


class DeviceLinking:
    def __init__(self, server):
        self.server = server
        self.lock = threading.Lock()
        self.sessions = {}
        self.started = {}
        self.starting = set()

    # ----------------------------------------------------------------- config

    def application_ids(self):
        dashboard = self.server._get_current_settings().get('dashboard', {})
        section = dashboard.get('discord_social_sdk')
        if not isinstance(section, dict) or 'application_ids' not in section:
            return set(DEFAULT_APPLICATION_IDS)
        raw = section.get('application_ids')
        if not isinstance(raw, list):
            return set()
        allowed = set()
        for value in raw:
            if isinstance(value, int) and not isinstance(value, bool):
                value = str(value)
            if isinstance(value, str) and SNOWFLAKE.fullmatch(value.strip()):
                allowed.add(value.strip())
        return allowed

    def owner(self, request):
        """One pending link per account (or per address when logins are off)."""
        dashboard = self.server._get_current_settings().get('dashboard', {})
        if dashboard.get('user_control', {}).get('enabled'):
            user = self.server.find_user_by_token(request.cookies.get('token'))
            if not user:
                raise DeviceError(401, 'login_required', '請先登入 aniGamerPlus 帳號。')
            return 'user:' + str(user.get('username', ''))
        return 'addr:' + (request.client.host if request.client else '')

    # ---------------------------------------------------------------- Discord

    def _post(self, path, data):
        """Never expose upstream bodies, codes or tokens to logs or exception text."""
        try:
            response = requests.post(API + path, data=data, timeout=(5, 10),
                                     headers={'Accept': 'application/json'})
            try:
                payload = response.json()
            except ValueError:
                payload = {}
            if not isinstance(payload, dict):
                payload = {}
            return response.status_code, payload, _retry_after(response, payload)
        except Exception:
            raise DeviceError(502, 'discord_unavailable', '目前無法連線至 Discord，請稍後再試。') from None

    @staticmethod
    def _upstream_error(payload):
        error = payload.get('error')
        return error if isinstance(error, str) and ERROR_CODE.fullmatch(error) else ''

    # ----------------------------------------------------------------- flows

    def _purge(self, now):
        for sid in [sid for sid, s in self.sessions.items() if s['expires'] <= now]:
            del self.sessions[sid]
        for owner in [o for o, at in self.started.items() if at + START_COOLDOWN <= now]:
            del self.started[owner]

    def start(self, request, body):
        application_id = body.get('application_id')
        if isinstance(application_id, int) and not isinstance(application_id, bool):
            application_id = str(application_id)
        if not isinstance(application_id, str) or not SNOWFLAKE.fullmatch(application_id):
            raise DeviceError(400, 'invalid_application', 'Discord 應用程式 ID 無效。')
        if application_id not in self.application_ids():
            raise DeviceError(403, 'application_not_allowed',
                              '這台伺服器沒有允許這個 Discord 應用程式。請管理員把 '
                              f'{application_id} 加進 config.json 的 '
                              'dashboard.discord_social_sdk.application_ids。')
        owner = self.owner(request)
        now = _now()
        with self.lock:
            self._purge(now)
            if owner in self.started or owner in self.starting:
                wait = max(1, self.started.get(owner, now) + START_COOLDOWN - now)
                raise DeviceError(429, 'too_many_requests', '請稍候幾秒再試。', retry_after=wait)
            # A new start replaces this owner's previous, unfinished link.
            self._drop_owner(owner)
            if len(self.sessions) + len(self.starting) >= MAX_SESSIONS:
                raise DeviceError(503, 'busy', '目前連結 Discord 的請求太多，請稍後再試。')
            self.started[owner] = now
            # Counted against the cap while Discord answers (up to the request timeout).
            self.starting.add(owner)
        try:
            return self._start(owner, application_id)
        finally:
            with self.lock:
                self.starting.discard(owner)

    def _drop_owner(self, owner):
        for sid in [sid for sid, s in self.sessions.items() if s['owner'] == owner]:
            del self.sessions[sid]

    def _start(self, owner, application_id):
        status, payload, retry_after = self._post('/oauth2/device/authorize', {
            'client_id': application_id, 'scope': SCOPE})
        if status == 429:
            raise DeviceError(503, 'discord_busy', 'Discord 暫時忙碌，請稍後再試。', retry_after=retry_after)
        if status != 200:
            error = DeviceError(502, 'discord_rejected', 'Discord 拒絕了這次連結要求，請稍後再試。')
            error.discord_error = self._upstream_error(payload)
            raise error
        device_code = payload.get('device_code')
        user_code = payload.get('user_code')
        uri = payload.get('verification_uri')
        complete = payload.get('verification_uri_complete')
        expires_in = payload.get('expires_in')
        interval = payload.get('interval')
        if (not isinstance(device_code, str) or not 0 < len(device_code) <= 512
                or not isinstance(user_code, str) or not USER_CODE.fullmatch(user_code)
                or not _discord_url(uri)
                or type(expires_in) is not int or expires_in <= 0):
            raise DeviceError(502, 'discord_failed', 'Discord 回應格式不正確，請稍後再試。')
        if not _discord_url(complete):
            # Optional in RFC 8628; Discord's own form is <verification_uri>?user_code=<code>.
            complete = uri + ('&' if '?' in uri else '?') + 'user_code=' + quote(user_code, safe='')
        expires_in = min(expires_in, MAX_LIFETIME)
        if type(interval) is not int or interval <= 0:
            interval = 5
        interval = min(interval, MAX_INTERVAL)

        sid = secrets.token_urlsafe(32)
        now = _now()
        with self.lock:
            self._drop_owner(owner)
            self.sessions[sid] = {
                'owner': owner, 'application_id': application_id,
                'device_code': device_code, 'expires': now + expires_in,
                'interval': interval, 'next_poll': now + interval, 'polling': False,
            }
        return {
            'id': sid,
            'user_code': user_code,
            'verification_uri': uri,
            'verification_uri_complete': complete,
            'expires_in': expires_in,
            'interval': interval,
        }

    def _session(self, request, body):
        sid = body.get('id')
        if not isinstance(sid, str) or not SESSION_ID.fullmatch(sid):
            raise DeviceError(400, 'invalid_id', '連結代碼無效。')
        return sid, self.owner(request)

    @staticmethod
    def _pending(session, now):
        return {'status': 'pending', 'interval': session['interval'],
                'expires_in': max(0, int(session['expires'] - now))}

    def poll(self, request, body):
        sid, owner = self._session(request, body)
        now = _now()
        with self.lock:
            self._purge(now)
            session = self.sessions.get(sid)
            if not session or session['owner'] != owner:
                # Expired sessions are purged above; to the TV they read the same.
                return {'status': 'expired'}
            if session['polling'] or now < session['next_poll']:
                return self._pending(session, now)
            session['polling'] = True
            device_code, application_id = session['device_code'], session['application_id']

        try:
            status, payload, retry_after = self._post('/oauth2/token', {
                'grant_type': DEVICE_GRANT, 'device_code': device_code,
                'client_id': application_id})
        except DeviceError:
            status, payload, retry_after = 0, {}, 0

        now = _now()
        with self.lock:
            session = self.sessions.get(sid)
            if session is None:
                return {'status': 'expired'}
            session['polling'] = False
            error = self._upstream_error(payload)
            # Terminal answers are 200 responses with a status, so a 5xx reaching
            # the TV always means "server or proxy trouble, keep waiting".
            if status == 200:
                del self.sessions[sid]
                return self._tokens(payload) or {'status': 'failed'}
            if error == 'slow_down':
                session['interval'] = min(session['interval'] + 5, MAX_INTERVAL)
            elif error in ('expired_token', 'invalid_grant'):
                del self.sessions[sid]
                return {'status': 'expired'}
            elif error == 'access_denied':
                del self.sessions[sid]
                return {'status': 'denied'}
            elif error != 'authorization_pending' and status not in (0, 429) and status < 500:
                del self.sessions[sid]
                failed = {'status': 'failed'}
                if error:
                    failed['discord_error'] = error
                return failed
            # Pending, slow_down, rate limited, or Discord/network trouble: wait.
            session['next_poll'] = now + max(session['interval'], retry_after)
            return self._pending(session, now)

    @staticmethod
    def _tokens(payload):
        access = payload.get('access_token')
        refresh = payload.get('refresh_token', '')
        token_type = payload.get('token_type', 'Bearer')
        expires_in = payload.get('expires_in', 0)
        scope = payload.get('scope', '')
        if (not isinstance(access, str) or not 0 < len(access) <= 4096
                or not isinstance(refresh, str) or len(refresh) > 4096
                or not isinstance(token_type, str) or token_type.lower() != 'bearer'
                or type(expires_in) is not int or expires_in < 0
                or not isinstance(scope, str) or len(scope) > 1024):
            return None
        return {'status': 'approved', 'access_token': access, 'refresh_token': refresh,
                'expires_in': expires_in, 'scope': scope}

    def cancel(self, request, body):
        sid, owner = self._session(request, body)
        with self.lock:
            session = self.sessions.get(sid)
            if session and session['owner'] == owner:
                del self.sessions[sid]
        return {'status': 'cancelled'}

    def dispatch(self, request, action, body):
        try:
            return _response(getattr(self, action)(request, body))
        except DeviceError as error:
            data = {'error': error.error, 'message': error.message}
            if getattr(error, 'discord_error', ''):
                data['discord_error'] = error.discord_error
            if error.retry_after > 0:
                data['retry_after'] = round(error.retry_after, 1)
            response = _response(data, error.status)
            if error.retry_after > 0:
                response.headers['Retry-After'] = str(max(1, int(error.retry_after + 0.999)))
            return response


def install(server):
    """Register the device-flow routes and return the backend."""
    backend = DeviceLinking(server)

    def make_endpoint(action):
        async def endpoint(request: Request):
            # Only application/json: a cross-site page cannot send it without a
            # CORS preflight, which this server never answers.
            content_type = request.headers.get('content-type', '').split(';')[0].strip().lower()
            if content_type != 'application/json':
                return _response({'error': 'unsupported_media_type',
                                  'message': '請求格式必須是 JSON。'}, 415)
            raw = await request.body()
            if len(raw) > MAX_BODY:
                return _response({'error': 'body_too_large', 'message': '請求資料過大。'}, 413)
            try:
                body = await request.json() if raw else {}
            except Exception:
                return _response({'error': 'invalid_json', 'message': '請求格式無效。'}, 400)
            if not isinstance(body, dict):
                return _response({'error': 'invalid_json', 'message': '請求格式無效。'}, 400)
            return await run_in_threadpool(backend.dispatch, request, action, body)
        return endpoint

    for action in ('start', 'poll', 'cancel'):
        server.app.add_api_route('/discord/device/' + action, make_endpoint(action),
                                 methods=['POST'], name='discord_device_' + action)
    return backend
