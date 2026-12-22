"""Owner-only confidential WHOOP OAuth broker; no health-summary endpoints.

Local reference service, Python standard library only. No credentials are bundled.
SQLite stores OAuth tokens in an owner-only directory, not encrypted at rest.
"""
from __future__ import annotations

import base64
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import datetime, timezone
import fcntl
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import stat
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

AUTH_URL = 'https://api.prod.whoop.com/oauth/oauth2/auth'
TOKEN_URL = 'https://api.prod.whoop.com/oauth/oauth2/token'
REVOKE_URL = 'https://api.prod.whoop.com/developer/v2/user/access'
READ_SCOPES = frozenset({'read:cycles', 'read:recovery', 'read:sleep', 'read:workout'})
SESSION_TTL = 600


def digest(value: str) -> str:
    return hashlib.sha256(value.encode('ascii')).hexdigest()


def challenge(verifier: str) -> str:
    return base64.urlsafe_b64encode(hashlib.sha256(verifier.encode('ascii')).digest()).decode().rstrip('=')


def timestamp(value: float) -> str:
    return datetime.fromtimestamp(value, timezone.utc).isoformat().replace('+00:00', 'Z')


class BrokerError(Exception):
    def __init__(self, code: str, status: int = 400):
        self.code, self.status = code, status
        super().__init__(code)


class ProviderError(Exception):
    """Deliberately carries no URL, response body, code or token."""


@dataclass(frozen=True)
class Config:
    public_origin: str
    client_id: str
    client_secret: str = field(repr=False)
    pairing_key: str = field(repr=False)

    def __post_init__(self):
        url = urllib.parse.urlsplit(self.public_origin)
        if (url.scheme != 'https' or not url.hostname or url.username or url.password
                or url.query or url.fragment or url.path not in ('', '/')):
            raise ValueError('public_origin_must_be_https_origin')
        if not self.client_id or not self.client_secret:
            raise ValueError('whoop_credentials_required')
        if not re.fullmatch(r'[A-Za-z0-9._~-]{32,256}', self.pairing_key, flags=re.ASCII):
            raise ValueError('pairing_key_requires_32_random_characters')

    @property
    def callback(self):
        return self.public_origin.rstrip('/') + '/oauth/callback'


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, newurl):
        return None


class WhoopProvider:
    def __init__(self, config: Config):
        self.config = config
        self.opener = urllib.request.build_opener(NoRedirect())

    def _tokens(self, fields):
        fields.update(client_id=self.config.client_id, client_secret=self.config.client_secret)
        request = urllib.request.Request(TOKEN_URL, data=urllib.parse.urlencode(fields).encode(),
                                         headers={'Content-Type': 'application/x-www-form-urlencoded'}, method='POST')
        try:
            with self.opener.open(request, timeout=20) as response:
                raw = response.read(65537)
                if response.status != 200 or len(raw) > 65536:
                    raise ProviderError()
                result = json.loads(raw)
                if not isinstance(result, dict):
                    raise ProviderError()
                return result
        except Exception:
            raise ProviderError() from None

    def exchange(self, code):
        return self._tokens({'grant_type': 'authorization_code', 'code': code,
                             'redirect_uri': self.config.callback})

    def refresh(self, refresh_token):
        return self._tokens({'grant_type': 'refresh_token', 'refresh_token': refresh_token, 'scope': 'offline'})

    def revoke(self, access_token):
        request = urllib.request.Request(REVOKE_URL, headers={'Authorization': 'Bearer ' + access_token}, method='DELETE')
        try:
            with self.opener.open(request, timeout=20) as response:
                if response.status != 204:
                    raise ProviderError()
        except Exception:
            # A 401 does not establish that the upstream grant was revoked.
            raise ProviderError() from None


class Store:
    """One process owns DB; RLock serializes refresh/revoke and FULL commits."""
    def __init__(self, directory: Path):
        self.directory = directory
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self._secure(directory, directory=True)
        self.lock_fd = self._open_private(directory / 'broker.lock')
        try:
            fcntl.flock(self.lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(self.lock_fd)
            raise ValueError('broker_directory_already_in_use') from None
        database = directory / 'broker.sqlite'
        descriptor = self._open_private(database)
        os.close(descriptor)
        self.db = sqlite3.connect(database, check_same_thread=False, isolation_level=None)
        self.db.row_factory = sqlite3.Row
        self.lock = threading.RLock()
        self.db.execute('PRAGMA journal_mode=DELETE')
        self.db.execute('PRAGMA synchronous=FULL')
        self.db.execute('PRAGMA secure_delete=ON')
        self.db.executescript('''
        CREATE TABLE IF NOT EXISTS sessions (
          id TEXT PRIMARY KEY, state_hash TEXT UNIQUE NOT NULL,
          challenge TEXT NOT NULL, expires REAL NOT NULL, scopes TEXT NOT NULL,
          status TEXT NOT NULL, failures INTEGER NOT NULL DEFAULT 0,
          connection_id TEXT);
        CREATE TABLE IF NOT EXISTS connections (
          id TEXT PRIMARY KEY, credential_hash TEXT UNIQUE, status TEXT NOT NULL,
          access TEXT, refresh TEXT, expires REAL, scopes TEXT NOT NULL,
          version INTEGER NOT NULL DEFAULT 1, refresh_safe INTEGER NOT NULL DEFAULT 1,
          disconnect_requested INTEGER NOT NULL DEFAULT 0, handoff_expires REAL);
        ''')
        # A previous process may have died after WHOOP rotated its token but
        # before SQLite committed. Never replay that now-uncertain refresh token.
        self.db.execute("UPDATE connections SET status=CASE WHEN disconnect_requested=1 THEN 'revocation_pending' ELSE 'reauth' END,refresh_safe=0 WHERE status='refreshing'")
        directory_fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)

    @staticmethod
    def _secure(path, directory=False):
        meta = path.lstat()
        if (stat.S_ISLNK(meta.st_mode) or meta.st_uid != os.getuid()
                or meta.st_mode & 0o077
                or (directory and not stat.S_ISDIR(meta.st_mode))
                or (not directory and not stat.S_ISREG(meta.st_mode))):
            raise ValueError('storage_requires_owner_only_regular_files')

    @classmethod
    def _open_private(cls, path):
        flags = os.O_RDWR | os.O_CREAT | getattr(os, 'O_NOFOLLOW', 0)
        descriptor = os.open(path, flags, 0o600)
        try:
            cls._secure(path)
            if os.fstat(descriptor).st_nlink != 1:
                raise ValueError('storage_hardlinks_forbidden')
            return descriptor
        except Exception:
            os.close(descriptor)
            raise

    @contextmanager
    def transaction(self):
        self.db.execute('BEGIN IMMEDIATE')
        try:
            yield
            self.db.execute('COMMIT')
        except BaseException:
            self.db.execute('ROLLBACK')
            raise

    def close(self):
        self.db.close()
        fcntl.flock(self.lock_fd, fcntl.LOCK_UN)
        os.close(self.lock_fd)


class Broker:
    def __init__(self, config: Config, store: Store, provider=None, clock=time.time):
        self.config, self.store = config, store
        self.provider, self.clock = provider or WhoopProvider(config), clock
        self.blocked = set()

    def _owner(self, bearer):
        if not isinstance(bearer, str) or not bearer.isascii() or not hmac.compare_digest(bearer, self.config.pairing_key):
            raise BrokerError('unauthorized', 401)

    @staticmethod
    def _text(value, pattern, code='invalid_request'):
        if not isinstance(value, str) or not re.fullmatch(pattern, value, flags=re.ASCII):
            raise BrokerError(code)
        return value

    def start(self, bearer, body):
        self._owner(bearer)
        proof = self._text(body.get('code_challenge'), r'[A-Za-z0-9_-]{43}')
        if body.get('code_challenge_method') != 'S256':
            raise BrokerError('s256_required')
        scopes = body.get('scopes')
        if (not isinstance(scopes, list) or not scopes or len(scopes) > 4
                or any(not isinstance(scope, str) or scope not in READ_SCOPES for scope in scopes)):
            raise BrokerError('invalid_scopes')
        scopes = sorted(set(scopes) | {'offline'})
        # WHOOP explicitly documents an eight-character generated state.
        # Separate session IDs and handoff credentials retain 256-bit entropy.
        session, state = secrets.token_urlsafe(32), secrets.token_urlsafe(6)
        expires = self.clock() + SESSION_TTL
        with self.store.lock, self.store.transaction():
            active = self.store.db.execute("SELECT COUNT(*) FROM sessions WHERE expires>? AND status IN ('pending','exchanging','ready')", (self.clock(),)).fetchone()[0]
            if active >= 5:
                raise BrokerError('too_many_sessions', 429)
            self.store.db.execute('INSERT INTO sessions (id,state_hash,challenge,expires,scopes,status) VALUES (?,?,?,?,?,?)',
                                  (session, digest(state), proof, expires, json.dumps(scopes), 'pending'))
        url = AUTH_URL + '?' + urllib.parse.urlencode({'response_type': 'code', 'client_id': self.config.client_id,
              'redirect_uri': self.config.callback, 'scope': ' '.join(scopes), 'state': state})
        return {'session_id': session, 'authorization_url': url, 'expires_at': timestamp(expires), 'poll_interval': 3}

    def _pair(self, result, scopes):
        if not isinstance(result, dict) or result.get('token_type', '').lower() != 'bearer':
            raise ProviderError()
        access, refresh, expiry = result.get('access_token'), result.get('refresh_token'), result.get('expires_in')
        if (not isinstance(access, str) or not 1 <= len(access) <= 16384
                or not isinstance(refresh, str) or not 1 <= len(refresh) <= 16384
                or any(not 0x21 <= ord(c) <= 0x7e for c in access + refresh)
                or type(expiry) is not int or not 1 <= expiry <= 604800):
            raise ProviderError()
        granted = result.get('scope')
        if granted is not None and (not isinstance(granted, str) or not set(scopes) <= set(granted.split())):
            raise ProviderError()
        return access, refresh, self.clock() + expiry

    def callback(self, query):
        state = self._text(query.get('state'), r'[A-Za-z0-9_-]{8}', 'invalid_state')
        with self.store.lock:
            row = self.store.db.execute('SELECT * FROM sessions WHERE state_hash=?', (digest(state),)).fetchone()
            if not row or row['status'] != 'pending' or row['expires'] <= self.clock():
                raise BrokerError('invalid_state')
            # Consume before remote exchange; callback retries never reuse code.
            self.store.db.execute("UPDATE sessions SET status='exchanging' WHERE id=?", (row['id'],))
            if query.get('error'):
                self.store.db.execute("UPDATE sessions SET status='failed' WHERE id=?", (row['id'],))
                raise BrokerError('authorization_denied')
            code = query.get('code')
            if not isinstance(code, str) or not 1 <= len(code) <= 4096 or any(c.isspace() for c in code):
                self.store.db.execute("UPDATE sessions SET status='failed' WHERE id=?", (row['id'],))
                raise BrokerError('invalid_request')
            access = None
            try:
                scopes = json.loads(row['scopes'])
                result = self.provider.exchange(code)
                candidate = result.get('access_token') if isinstance(result, dict) else None
                if isinstance(candidate, str) and 1 <= len(candidate) <= 16384 and not any(c.isspace() for c in candidate):
                    access = candidate
                access, refresh, expires = self._pair(result, scopes)
                connection = secrets.token_urlsafe(32)
                with self.store.transaction():
                    self.store.db.execute('INSERT INTO connections (id,status,access,refresh,expires,scopes,handoff_expires) VALUES (?,?,?,?,?,?,?)',
                                          (connection, 'handoff_pending', access, refresh, expires, row['scopes'], row['expires']))
                    self.store.db.execute("UPDATE sessions SET status='ready',connection_id=? WHERE id=?", (connection, row['id']))
            except Exception:
                if access:
                    try:
                        self.provider.revoke(access)
                    except Exception:
                        pass
                self.store.db.execute("UPDATE sessions SET status='failed' WHERE id=?", (row['id'],))
                raise BrokerError('authorization_failed', 502) from None

    def handoff(self, bearer, body):
        self._owner(bearer)
        session = self._text(body.get('session_id'), r'[A-Za-z0-9_-]{43}')
        verifier = self._text(body.get('code_verifier'), r'[A-Za-z0-9._~-]{43,128}')
        with self.store.lock:
            row = self.store.db.execute('SELECT * FROM sessions WHERE id=?', (session,)).fetchone()
            if not row or row['expires'] <= self.clock() or row['status'] == 'consumed':
                raise BrokerError('session_expired_or_consumed', 410)
            if row['failures'] >= 5:
                raise BrokerError('session_locked', 410)
            if not hmac.compare_digest(challenge(verifier), row['challenge']):
                self.store.db.execute('UPDATE sessions SET failures=failures+1 WHERE id=?', (session,))
                raise BrokerError('invalid_proof', 401)
            if row['status'] in ('pending', 'exchanging'):
                return 202, {'status': 'pending'}
            if row['status'] != 'ready':
                raise BrokerError('authorization_failed', 409)
            credential = secrets.token_urlsafe(32)
            with self.store.transaction():
                self.store.db.execute("UPDATE connections SET status='handoff_issued',credential_hash=? WHERE id=? AND status='handoff_pending'", (digest(credential), row['connection_id']))
                self.store.db.execute("UPDATE sessions SET status='consumed' WHERE id=?", (session,))
            return 200, {'account_connection_key': row['connection_id'], 'broker_session_token': credential, 'scopes': json.loads(row['scopes'])}

    def _connection(self, bearer, allow_blocked=False):
        if not isinstance(bearer, str) or not re.fullmatch(r'[A-Za-z0-9_-]{43}', bearer, flags=re.ASCII):
            raise BrokerError('unauthorized', 401)
        row = self.store.db.execute('SELECT * FROM connections WHERE credential_hash=?', (digest(bearer),)).fetchone()
        if not row:
            raise BrokerError('unauthorized', 401)
        if row['id'] in self.blocked and not allow_blocked:
            raise BrokerError('reauthorization_required', 401)
        return row

    def _refresh(self, row, final_status='active'):
        identity = row['id']
        # This FULL commit must precede the external rotation. Restart treats a
        # stranded marker as reauth; SQLite and WHOOP cannot share a transaction.
        self.store.db.execute("UPDATE connections SET status='refreshing',refresh_safe=0 WHERE id=?", (identity,))
        try:
            access, refresh, expires = self._pair(self.provider.refresh(row['refresh']), json.loads(row['scopes']))
            with self.store.transaction():
                self.store.db.execute("UPDATE connections SET access=?,refresh=?,expires=?,version=version+1,status=?,refresh_safe=1 WHERE id=?", (access, refresh, expires, final_status, identity))
        except Exception:
            self.blocked.add(identity)
            try:
                self.store.db.execute("UPDATE connections SET status='reauth' WHERE id=?", (identity,))
            except sqlite3.Error:
                pass
            raise BrokerError('reauthorization_required', 401) from None
        return self.store.db.execute('SELECT * FROM connections WHERE id=?', (identity,)).fetchone()

    def token(self, bearer, body):
        forced = body.get('force_refresh', False)
        if type(forced) is not bool or (forced and (type(body.get('token_version')) is not int or body['token_version'] < 1)):
            raise BrokerError('invalid_request')
        with self.store.lock:
            row = self._connection(bearer)
            if row['status'] == 'handoff_issued':
                if row['handoff_expires'] <= self.clock():
                    self.store.db.execute("UPDATE connections SET status='revocation_pending',disconnect_requested=1 WHERE id=?", (row['id'],))
                    raise BrokerError('reauthorization_required', 401)
                # Mobile must durably save its credential before this first
                # authenticated token request. A lost handoff otherwise expires.
                self.store.db.execute("UPDATE connections SET status='active' WHERE id=?", (row['id'],))
                row = self.store.db.execute('SELECT * FROM connections WHERE id=?', (row['id'],)).fetchone()
            if row['status'] != 'active':
                raise BrokerError('reauthorization_required', 401)
            if forced and body['token_version'] > row['version']:
                raise BrokerError('invalid_token_version')
            if row['expires'] <= self.clock() + 60 or (forced and body['token_version'] == row['version']):
                row = self._refresh(row)
            return {'access_token': row['access'], 'expires_at': timestamp(row['expires']),
                    'scopes': json.loads(row['scopes']), 'token_version': row['version']}

    def _revoke(self, row):
        # Disconnect is durable before networking; token() rejects this status.
        self.store.db.execute("UPDATE connections SET status='revocation_pending',disconnect_requested=1 WHERE id=?", (row['id'],))
        if row['expires'] is not None and row['expires'] <= self.clock() + 60 and row['refresh_safe']:
            try:
                row = self._refresh(row, final_status='revocation_pending')
            except BrokerError:
                # Keep durable retry metadata but never reuse uncertain refresh.
                self.store.db.execute("UPDATE connections SET status='revocation_pending' WHERE id=?", (row['id'],))
        try:
            self.provider.revoke(row['access'])
        except Exception:
            return False
        self.store.db.execute("UPDATE connections SET status='revoked',access=NULL,refresh=NULL,expires=NULL WHERE id=?", (row['id'],))
        return True

    def disconnect(self, bearer):
        with self.store.lock:
            row = self._connection(bearer, allow_blocked=True)
            if row['status'] == 'revoked':
                return {'disconnected': True, 'revocation_pending': False}
            revoked = self._revoke(row)
            return {'disconnected': True, 'revocation_pending': not revoked}

    def maintenance(self):
        """Retry revocation without serving data; reap expired browser sessions."""
        with self.store.lock:
            expired = self.store.db.execute("SELECT connection_id FROM sessions WHERE expires<=? AND status='ready'", (self.clock(),)).fetchall()
            for session in expired:
                self.store.db.execute("UPDATE connections SET status='revocation_pending' WHERE id=? AND status='handoff_pending'", (session['connection_id'],))
            self.store.db.execute("UPDATE connections SET status='revocation_pending',disconnect_requested=1 WHERE status='handoff_issued' AND handoff_expires<=?", (self.clock(),))
            for row in self.store.db.execute("SELECT * FROM connections WHERE status='revocation_pending'").fetchall():
                self._revoke(row)
            self.store.db.execute('DELETE FROM sessions WHERE expires<=?', (self.clock(),))
