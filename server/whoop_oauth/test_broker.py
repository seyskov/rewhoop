"""Synthetic OAuth, durable rotation and local HTTP tests; no WHOOP network."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stderr
import io
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import threading
import unittest
import urllib.parse
import urllib.request
import urllib.error

from broker import Broker, BrokerError, Config, ProviderError, Store, WhoopProvider, challenge
from main import Server


class FakeWhoop:
    def __init__(self):
        self.exchanges, self.rotations, self.revocations = [], [], []
        self.fail_refresh, self.fail_revoke = False, False

    def pair(self, version):
        return {'access_token': f'synthetic-access-{version}', 'refresh_token': f'synthetic-refresh-{version}',
                'expires_in': 3600, 'token_type': 'Bearer'}

    def exchange(self, code):
        self.exchanges.append(code)
        return self.pair(1)

    def refresh(self, refresh):
        self.rotations.append(refresh)
        if self.fail_refresh:
            raise ProviderError()
        return self.pair(len(self.rotations) + 1)

    def revoke(self, access):
        self.revocations.append(access)
        if self.fail_revoke:
            raise ProviderError()


class BrokerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.directory = Path(self.temp.name) / 'private'
        self.config = Config('https://example.invalid', 'synthetic-client', 'synthetic-secret', 'synthetic-owner-key-' * 3)
        self.provider = FakeWhoop()
        self.store = Store(self.directory)
        self.now = 1800000000
        self.broker = Broker(self.config, self.store, self.provider, lambda: self.now)
        self.verifier = 'synthetic-proof-verifier-' * 3

    def tearDown(self):
        self.store.close()
        self.temp.cleanup()

    def start(self):
        return self.broker.start(self.config.pairing_key, {'code_challenge': challenge(self.verifier),
                                 'code_challenge_method': 'S256', 'scopes': ['read:sleep', 'read:cycles']})

    def authorize(self):
        session = self.start()
        state = urllib.parse.parse_qs(urllib.parse.urlsplit(session['authorization_url']).query)['state'][0]
        self.broker.callback({'state': state, 'code': 'synthetic-code'})
        status, result = self.broker.handoff(self.config.pairing_key, {'session_id': session['session_id'], 'code_verifier': self.verifier})
        self.assertEqual(status, 200)
        return session, result

    def assertError(self, code, fn, *args):
        with self.assertRaises(BrokerError) as error:
            fn(*args)
        self.assertEqual(error.exception.code, code)

    def test_pairing_scope_proof_and_pending(self):
        self.assertError('unauthorized', self.broker.start, 'wrong', {})
        body = {'code_challenge': challenge(self.verifier), 'code_challenge_method': 'plain', 'scopes': ['read:sleep']}
        self.assertError('s256_required', self.broker.start, self.config.pairing_key, body)
        body.update(code_challenge_method='S256', scopes=['read:profile'])
        self.assertError('invalid_scopes', self.broker.start, self.config.pairing_key, body)
        session = self.start()
        handoff = {'session_id': session['session_id'], 'code_verifier': self.verifier}
        self.assertEqual(self.broker.handoff(self.config.pairing_key, handoff), (202, {'status': 'pending'}))
        self.assertEqual(self.provider.exchanges, [])
        self.assertNotIn('synthetic-secret', session['authorization_url'])
        state = urllib.parse.parse_qs(urllib.parse.urlsplit(session['authorization_url']).query)['state'][0]
        self.assertEqual(len(state), 8)

    def test_owner_bound_session_budget_and_denied_callback(self):
        sessions = [self.start() for _ in range(5)]
        self.assertError('too_many_sessions', self.start)
        session = sessions[0]
        proof = {'session_id': session['session_id'], 'code_verifier': self.verifier}
        self.assertError('unauthorized', self.broker.handoff, 'foreign-owner', proof)
        state = urllib.parse.parse_qs(urllib.parse.urlsplit(session['authorization_url']).query)['state'][0]
        self.assertError('authorization_denied', self.broker.callback, {'state': state, 'error': 'access_denied'})
        self.assertError('authorization_failed', self.broker.handoff, self.config.pairing_key, proof)
        self.assertEqual(self.provider.exchanges, [])

    def test_malformed_tokens_and_insufficient_granted_scope_are_not_served(self):
        for mutation in ({'expires_in': True}, {'refresh_token': ''}, {'access_token': 'has whitespace'},
                         {'token_type': 'MAC'}, {'scope': 'offline'}):
            pair = self.provider.pair(1)
            pair.update(mutation)
            with self.assertRaises(ProviderError):
                self.broker._pair(pair, ['offline', 'read:sleep'])

    def test_callback_state_single_use_and_handoff_not_bearer(self):
        self.assertError('invalid_state', self.broker.callback, {'state': 'unknown-state', 'code': 'fake'})
        session, result = self.authorize()
        state = urllib.parse.parse_qs(urllib.parse.urlsplit(session['authorization_url']).query)['state'][0]
        self.assertError('invalid_state', self.broker.callback, {'state': state, 'code': 'fake'})
        self.assertError('session_expired_or_consumed', self.broker.handoff, self.config.pairing_key,
                         {'session_id': session['session_id'], 'code_verifier': self.verifier})
        self.assertNotIn(result['broker_session_token'], self.store.db.execute('SELECT credential_hash FROM connections').fetchone()[0])
        self.assertError('unauthorized', self.broker.token, session['session_id'], {})

    def test_wrong_verifier_locks_after_five_and_expiry(self):
        session = self.start()
        wrong = {'session_id': session['session_id'], 'code_verifier': 'x' * 43}
        for _ in range(5):
            self.assertError('invalid_proof', self.broker.handoff, self.config.pairing_key, wrong)
        self.assertError('session_locked', self.broker.handoff, self.config.pairing_key, wrong)
        self.now += 601
        self.assertError('session_expired_or_consumed', self.broker.handoff, self.config.pairing_key, wrong)

    def test_durable_pair_rotation_serialized_and_version_deduplicated(self):
        _, result = self.authorize()
        credential = result['broker_session_token']
        self.assertEqual(self.broker.token(credential, {})['token_version'], 1)
        with ThreadPoolExecutor(max_workers=8) as pool:
            responses = list(pool.map(lambda _: self.broker.token(credential, {'force_refresh': True, 'token_version': 1}), range(8)))
        self.assertEqual(self.provider.rotations, ['synthetic-refresh-1'])
        self.assertEqual({r['token_version'] for r in responses}, {2})
        self.store.close()
        self.store = Store(self.directory)
        self.broker = Broker(self.config, self.store, self.provider, lambda: self.now)
        self.assertEqual(self.broker.token(credential, {})['access_token'], 'synthetic-access-2')
        self.assertError('invalid_request', self.broker.token, credential, {'force_refresh': True})
        self.assertError('invalid_token_version', self.broker.token, credential, {'force_refresh': True, 'token_version': 99})

    def test_rotation_ambiguous_failure_never_reuses_old_refresh(self):
        _, result = self.authorize()
        self.provider.fail_refresh = True
        credential = result['broker_session_token']
        self.assertError('reauthorization_required', self.broker.token, credential, {'force_refresh': True, 'token_version': 1})
        self.assertError('reauthorization_required', self.broker.token, credential, {})
        self.assertEqual(len(self.provider.rotations), 1)
        self.assertTrue(self.broker.disconnect(credential)['disconnected'])

    def test_rotation_atomic_save_failure_does_not_return_new_access(self):
        _, result = self.authorize()
        self.store.db.executescript("""CREATE TEMP TRIGGER fail_save BEFORE UPDATE ON connections
            WHEN NEW.version > OLD.version BEGIN SELECT RAISE(ABORT,'synthetic disk fault'); END;""")
        credential = result['broker_session_token']
        self.assertError('reauthorization_required', self.broker.token, credential, {'force_refresh': True, 'token_version': 1})
        row = self.store.db.execute('SELECT * FROM connections').fetchone()
        self.assertEqual((row['access'], row['version'], row['refresh_safe']), ('synthetic-access-1', 1, 0))
        self.assertError('reauthorization_required', self.broker.token, credential, {})

    def test_restart_inflight_rotation_requires_reauth(self):
        _, result = self.authorize()
        self.store.db.execute("UPDATE connections SET status='refreshing',refresh_safe=0")
        self.store.close()
        self.store = Store(self.directory)
        self.broker = Broker(self.config, self.store, self.provider, lambda: self.now)
        self.assertError('reauthorization_required', self.broker.token, result['broker_session_token'], {})
        self.assertEqual(self.provider.rotations, [])

    def test_disconnect_revoke_retry_is_durable_and_invalidates_immediately(self):
        _, result = self.authorize()
        credential = result['broker_session_token']
        self.provider.fail_revoke = True
        self.assertTrue(self.broker.disconnect(credential)['revocation_pending'])
        self.assertError('reauthorization_required', self.broker.token, credential, {})
        self.provider.fail_revoke = False
        self.broker.maintenance()
        self.assertFalse(self.broker.disconnect(credential)['revocation_pending'])
        row = self.store.db.execute('SELECT * FROM connections').fetchone()
        self.assertIsNone(row['refresh'])
        self.assertIsNone(row['access'])

    def test_disconnect_expired_access_refreshes_only_for_revocation(self):
        _, result = self.authorize()
        self.now += 3600
        response = self.broker.disconnect(result['broker_session_token'])
        self.assertFalse(response['revocation_pending'])
        self.assertEqual(self.provider.revocations, ['synthetic-access-2'])
        self.assertError('reauthorization_required', self.broker.token, result['broker_session_token'], {})

    def test_restart_during_disconnect_rotation_retains_revoke_intent(self):
        _, result = self.authorize()
        self.store.db.execute("UPDATE connections SET status='refreshing',refresh_safe=0,disconnect_requested=1")
        self.store.close()
        self.store = Store(self.directory)
        self.broker = Broker(self.config, self.store, self.provider, lambda: self.now)
        self.assertError('reauthorization_required', self.broker.token, result['broker_session_token'], {})
        self.broker.maintenance()
        self.assertEqual(self.provider.rotations, [])
        self.assertEqual(self.provider.revocations, ['synthetic-access-1'])

    def test_unclaimed_callback_expires_and_revokes_orphan(self):
        session = self.start()
        state = urllib.parse.parse_qs(urllib.parse.urlsplit(session['authorization_url']).query)['state'][0]
        self.broker.callback({'state': state, 'code': 'synthetic-code'})
        self.now += 601
        self.broker.maintenance()
        self.assertEqual(self.provider.revocations, ['synthetic-access-1'])
        self.assertEqual(self.store.db.execute('SELECT COUNT(*) FROM sessions').fetchone()[0], 0)

    def test_dropped_handoff_response_expires_without_unowned_active_grant(self):
        _, result = self.authorize()
        self.assertEqual(self.store.db.execute('SELECT status FROM connections').fetchone()[0], 'handoff_issued')
        self.now += 601
        self.broker.maintenance()
        self.assertEqual(self.provider.revocations, ['synthetic-access-1'])
        self.assertError('reauthorization_required', self.broker.token, result['broker_session_token'], {})

    def test_first_authenticated_token_confirms_credential_delivery(self):
        _, result = self.authorize()
        self.broker.token(result['broker_session_token'], {})
        self.now += 601
        self.broker.maintenance()
        self.assertEqual(self.provider.revocations, [])
        self.assertEqual(self.broker.token(result['broker_session_token'], {})['token_version'], 1)

    def test_storage_permissions_lock_and_config(self):
        self.assertEqual(self.directory.stat().st_mode & 0o777, 0o700)
        self.assertEqual((self.directory / 'broker.sqlite').stat().st_mode & 0o777, 0o600)
        with self.assertRaises(ValueError):
            Store(self.directory)
        unsafe = Path(self.temp.name) / 'unsafe'
        unsafe.mkdir(mode=0o755)
        with self.assertRaises(ValueError):
            Store(unsafe)
        with self.assertRaises(ValueError):
            Config('http://example.invalid', 'fake', 'fake', 'x' * 32)
        self.assertNotIn('synthetic-secret', repr(self.config))

    def test_http_contract_and_no_oauth_query_logs(self):
        server = Server(('127.0.0.1', 0), self.broker)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        origin = f'http://127.0.0.1:{server.server_port}'
        captured = io.StringIO()
        try:
            with redirect_stderr(captured):
                request = urllib.request.Request(origin + '/v1/auth/sessions', data=b'{}', headers={'Content-Type': 'application/json'})
                with self.assertRaises(urllib.error.HTTPError) as error:
                    urllib.request.urlopen(request)
                self.assertEqual(error.exception.code, 401)
                self.assertEqual(json.loads(error.exception.read()), {'error': 'unauthorized'})
                self.assertEqual(error.exception.headers['Cache-Control'], 'no-store')
                error.exception.close()
                with self.assertRaises(urllib.error.HTTPError) as error:
                    urllib.request.urlopen(origin + '/oauth/callback?state=synthetic-sensitive-state&code=synthetic-sensitive-code')
                self.assertNotIn(b'synthetic-sensitive', error.exception.read())
                error.exception.close()
            self.assertEqual(captured.getvalue(), '')
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

    def test_full_http_contract_without_real_provider_network(self):
        server = Server(('127.0.0.1', 0), self.broker)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        origin = f'http://127.0.0.1:{server.server_port}'

        def post(path, credential, body):
            request = urllib.request.Request(origin + path, data=json.dumps(body).encode(),
                headers={'Content-Type': 'application/json', 'Authorization': 'Bearer ' + credential})
            with urllib.request.urlopen(request) as response:
                return response.status, json.load(response)
        try:
            status, session = post('/v1/auth/sessions', self.config.pairing_key,
                {'code_challenge': challenge(self.verifier), 'code_challenge_method': 'S256', 'scopes': ['read:sleep']})
            self.assertEqual(status, 201)
            status, pending = post('/v1/auth/handoff', self.config.pairing_key,
                {'session_id': session['session_id'], 'code_verifier': self.verifier})
            self.assertEqual(status, 202)
            state = urllib.parse.parse_qs(urllib.parse.urlsplit(session['authorization_url']).query)['state'][0]
            with urllib.request.urlopen(origin + '/oauth/callback?' + urllib.parse.urlencode({'state': state, 'code': 'synthetic-http-code'})) as response:
                self.assertNotIn(b'synthetic-http-code', response.read())
            _, handoff = post('/v1/auth/handoff', self.config.pairing_key,
                {'session_id': session['session_id'], 'code_verifier': self.verifier})
            credential = handoff['broker_session_token']
            _, access = post('/v1/token', credential, {})
            self.assertEqual(access['token_version'], 1)
            _, disconnected = post('/v1/disconnect', credential, {})
            self.assertFalse(disconnected['revocation_pending'])
        finally:
            server.shutdown()
            server.server_close()
            thread.join()


class ProviderTests(unittest.TestCase):
    def test_upstream_requests_fixed_endpoints_timeout_no_redirect_no_body_leak(self):
        config = Config('https://example.invalid', 'synthetic-client', 'synthetic-secret', 'x' * 32)
        provider = WhoopProvider(config)

        class Response(io.BytesIO):
            status = 200
        class Opener:
            def __init__(self):
                self.requests = []
                self.data = b'{"token_type":"Bearer"}'
            def open(self, request, timeout):
                self.requests.append((request, timeout))
                return Response(self.data)
        opener = Opener()
        provider.opener = opener
        provider.exchange('synthetic-code')
        request, timeout = opener.requests[-1]
        self.assertEqual(request.full_url, 'https://api.prod.whoop.com/oauth/oauth2/token')
        self.assertEqual(timeout, 20)
        self.assertEqual(urllib.parse.parse_qs(request.data.decode())['redirect_uri'], ['https://example.invalid/oauth/callback'])
        self.assertFalse(any(handler.__class__.__name__ == 'HTTPRedirectHandler' for handler in WhoopProvider(config).opener.handlers))
        for raw in (b'not-json-synthetic-secret', b'[]', b'x' * 65537):
            opener.data = raw
            with self.assertRaises(ProviderError) as error:
                provider.refresh('synthetic-refresh')
            self.assertEqual(str(error.exception), '')

    def test_revocation_requires_confirmed_204_not_401(self):
        provider = WhoopProvider(Config('https://example.invalid', 'fake', 'fake', 'x' * 32))
        class Response(io.BytesIO):
            status = 204
        class Opener:
            fail = False
            def open(self, request, timeout):
                if self.fail:
                    raise urllib.error.HTTPError(request.full_url, 401, 'synthetic secret body', {}, None)
                self.request = request
                return Response()
        opener = Opener()
        provider.opener = opener
        provider.revoke('synthetic-access')
        self.assertEqual(opener.request.get_method(), 'DELETE')
        self.assertEqual(opener.request.full_url, 'https://api.prod.whoop.com/developer/v2/user/access')
        opener.fail = True
        with self.assertRaises(ProviderError) as error:
            provider.revoke('synthetic-access')
        self.assertEqual(str(error.exception), '')


if __name__ == '__main__':
    unittest.main()
