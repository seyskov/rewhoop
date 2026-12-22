"""Loopback HTTP adapter. Put TLS/access limits in front before any deployment."""
from __future__ import annotations
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import threading
import urllib.parse

from broker import Broker, BrokerError, Config, Store


class Server(ThreadingHTTPServer):
    # server_close() waits for accepted requests before the DB is closed.
    daemon_threads = False
    request_queue_size = 16

    def __init__(self, address, broker):
        self.broker = broker
        self.slots = threading.BoundedSemaphore(32)
        super().__init__(address, Handler)

    def process_request(self, request, address):
        if not self.slots.acquire(blocking=False):
            request.close()
            return
        super().process_request(request, address)

    def process_request_thread(self, request, address):
        try:
            super().process_request_thread(request, address)
        finally:
            self.slots.release()

    def handle_error(self, request, client_address):
        # Broken pipes / malformed requests must not emit request context.
        pass


class Handler(BaseHTTPRequestHandler):
    server_version = 'ReWhoopBroker'
    sys_version = ''

    def setup(self):
        super().setup()
        self.connection.settimeout(10)

    def log_message(self, *_args):
        # Request targets include OAuth codes/state. Never use access logs here.
        pass

    def log_error(self, *_args):
        pass

    def send_error(self, code, message=None, explain=None):
        # BaseHTTPRequestHandler can otherwise reflect malformed request lines.
        self.reply(code, {'error': 'http_request_rejected'})

    def reply(self, status, value, html=False):
        raw = value.encode() if html else json.dumps(value).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'text/html; charset=utf-8' if html else 'application/json')
        self.send_header('Content-Length', str(len(raw)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Pragma', 'no-cache')
        self.send_header('Referrer-Policy', 'no-referrer')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Content-Security-Policy', "default-src 'none'; frame-ancestors 'none'")
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(raw)
        self.close_connection = True

    def do_GET(self):
        target = urllib.parse.urlsplit(self.path)
        if target.path != '/oauth/callback':
            self.reply(404, {'error': 'not_found'})
            return
        try:
            if len(self.path) > 8192:
                raise BrokerError('invalid_request')
            pairs = urllib.parse.parse_qs(target.query, keep_blank_values=True, max_num_fields=8)
            if any(len(values) != 1 for values in pairs.values()):
                raise BrokerError('invalid_request')
            self.server.broker.callback({key: values[0] for key, values in pairs.items()})
            self.reply(200, '<!doctype html><title>ReWhoop</title><p>Authorization completed. Return to ReWhoop.</p>', html=True)
        except BrokerError:
            self.reply(400, '<!doctype html><title>ReWhoop</title><p>Authorization could not finish. Return to ReWhoop and try again.</p>', html=True)
        except Exception:
            self.reply(503, {'error': 'service_unavailable'})

    def do_POST(self):
        try:
            if self.path not in ('/v1/auth/sessions', '/v1/auth/handoff', '/v1/token', '/v1/disconnect'):
                raise BrokerError('not_found', 404)
            if self.headers.get('Transfer-Encoding') or len(self.headers.get_all('Content-Length', [])) != 1:
                raise BrokerError('invalid_request')
            length = int(self.headers['Content-Length'])
            if not 0 < length <= 8192 or self.headers.get_content_type() != 'application/json':
                raise BrokerError('invalid_request')
            body = json.loads(self.rfile.read(length))
            if not isinstance(body, dict):
                raise BrokerError('invalid_request')
            auth = self.headers.get_all('Authorization', [])
            if len(auth) != 1 or not auth[0].startswith('Bearer '):
                raise BrokerError('unauthorized', 401)
            bearer = auth[0][7:]
            broker = self.server.broker
            if self.path == '/v1/auth/sessions':
                self.reply(201, broker.start(bearer, body))
            elif self.path == '/v1/auth/handoff':
                self.reply(*broker.handoff(bearer, body))
            elif self.path == '/v1/token':
                self.reply(200, broker.token(bearer, body))
            else:
                self.reply(200, broker.disconnect(bearer))
        except BrokerError as error:
            self.reply(error.status, {'error': error.code})
        except (ValueError, UnicodeError, TypeError):
            self.reply(400, {'error': 'invalid_request'})
        except Exception:
            # No traceback/request body/upstream body in HTTP or stderr.
            self.reply(503, {'error': 'service_unavailable'})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--data-dir', type=Path, default=Path('data'))
    parser.add_argument('--port', type=int, default=8787)
    parser.add_argument('--bind', choices=['127.0.0.1', '0.0.0.0'], default='127.0.0.1',
                        help='0.0.0.0 is for a container behind an explicit loopback host publish')
    parser.add_argument('--maintenance', action='store_true')
    args = parser.parse_args()
    try:
        config = Config(os.environ['WHOOP_PUBLIC_ORIGIN'], os.environ['WHOOP_CLIENT_ID'],
                        os.environ['WHOOP_CLIENT_SECRET'], os.environ['WHOOP_OWNER_PAIRING_KEY'])
        store = Store(args.data_dir)
    except Exception:
        parser.exit(2, 'Broker requires HTTPS public origin, server credentials, owner pairing key and private storage.\n')
    broker = Broker(config, store)
    if args.maintenance:
        broker.maintenance()
        store.close()
        return
    server = Server((args.bind, args.port), broker)
    stop = threading.Event()

    def maintain():
        while not stop.wait(60):
            try:
                broker.maintenance()
            except Exception:
                pass
    maintenance_thread = threading.Thread(target=maintain, daemon=True)
    maintenance_thread.start()
    print('ReWhoop OAuth reference broker started; no request or OAuth payload logging.', flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        stop.set()
        server.server_close()
        maintenance_thread.join()
        with store.lock:
            store.close()


if __name__ == '__main__':
    main()
