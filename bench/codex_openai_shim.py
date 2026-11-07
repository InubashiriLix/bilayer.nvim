#!/usr/bin/env python3
"""A small local OpenAI chat-completions endpoint backed by the Codex CLI login.

The benchmark harness only knows how to POST a chat-completions request. This
shim accepts that request, flattens its messages into one prompt, runs
`codex exec` with that prompt, and returns the agent's last message as
`choices[1].message.content`.

The incoming Authorization header is ignored: the local Codex login is the
credential.

Run it with:  python3 bench/codex_openai_shim.py [--port 8766]
"""

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CODEX = os.environ.get('CODEX_SHIM_CODEX', 'codex')
DEFAULT_MODEL = os.environ.get('CODEX_SHIM_DEFAULT_MODEL', 'gpt-6.1-sol')
REQUEST_TIMEOUT_S = float(os.environ.get('CODEX_SHIM_TIMEOUT_S', '215'))
# One codex run at a time. The harness is sequential, and this keeps the Codex
# CLI's own session state from being touched by two runs at once.
RUN_LOCK = threading.Lock()


def log(message):
    """Write one line to stderr, immediately."""
    sys.stderr.write('[shim] %s\n' % message)
    sys.stderr.flush()


def content_text(content):
    """Return the text of a message content field, which may be a string or a list."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for part in content:
            if isinstance(part, str):
                parts.append(part)
            elif isinstance(part, dict) and isinstance(part.get('text'), str):
                parts.append(part['text'])
        return '\n'.join(parts)
    return ''


def flatten_messages(messages):
    """Turn the chat messages into one prompt, in order.

    System messages keep their role label so the agent can tell instructions
    from the user's text. User messages are passed through verbatim; the
    benchmark puts its whole instruction and code in a single user message.
    """
    blocks = []
    for message in messages:
        if not isinstance(message, dict):
            continue
        role = str(message.get('role') or 'user')
        text = content_text(message.get('content'))
        if text == '':
            continue
        if role == 'system':
            blocks.append('system: ' + text)
        elif role == 'assistant':
            blocks.append('assistant: ' + text)
        else:
            blocks.append(text)
    return '\n\n'.join(blocks)


def kill_group(process):
    """Kill the codex process and every child it started."""
    if process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        try:
            process.kill()
        except ProcessLookupError:
            pass


def read_text(path):
    try:
        with open(path, 'r', encoding='utf-8', errors='replace') as handle:
            return handle.read()
    except OSError:
        return ''


def run_codex(prompt, model):
    """Run one `codex exec` and return its last message.

    Raises RuntimeError with a short reason when the run fails.
    """
    workdir = tempfile.mkdtemp(prefix='codex-shim-')
    last_path = os.path.join(workdir, 'last-message.txt')
    error_path = os.path.join(workdir, 'stderr.txt')
    command = [
        CODEX,
        'exec',
        '--ephemeral',
        '-s',
        'read-only',
        '--skip-git-repo-check',
        '-C',
        workdir,
        '-o',
        last_path,
        '-m',
        model,
        '-',
    ]
    try:
        with RUN_LOCK:
            with open(error_path, 'wb') as error_file:
                process = subprocess.Popen(
                    command,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.DEVNULL,
                    stderr=error_file,
                    cwd=workdir,
                    start_new_session=True,
                )
                try:
                    process.communicate(prompt.encode('utf-8'), timeout=REQUEST_TIMEOUT_S)
                except subprocess.TimeoutExpired:
                    kill_group(process)
                    process.wait()
                    raise RuntimeError(
                        'codex exec did not finish within %.0f s' % REQUEST_TIMEOUT_S
                    )
        if process.returncode != 0:
            detail = read_text(error_path).strip().replace('\n', ' ')
            raise RuntimeError(
                'codex exec exited %d: %s' % (process.returncode, detail[-400:] or 'no stderr')
            )
        text = read_text(last_path).strip()
        if text == '':
            detail = read_text(error_path).strip().replace('\n', ' ')
            raise RuntimeError('codex exec wrote no last message: %s' % (detail[-400:] or 'no stderr'))
        return text
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    server_version = 'codex-openai-shim/1.0'

    def log_message(self, fmt, *args):
        # Silence the default per-connection log; requests log their own line.
        pass

    def send_json(self, status, payload):
        body = json.dumps(payload).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_error_json(self, status, message, kind='codex_shim_error'):
        self.send_json(status, {'error': {'message': message, 'type': kind, 'param': None, 'code': kind}})

    def send_completion(self, model, text):
        self.send_json(
            200,
            {
                'id': 'chatcmpl-' + uuid.uuid4().hex,
                'object': 'chat.completion',
                'created': int(time.time()),
                'model': model,
                'choices': [
                    {
                        'index': 0,
                        'message': {'role': 'assistant', 'content': text},
                        'finish_reason': 'stop',
                    }
                ],
                'usage': {'prompt_tokens': 0, 'completion_tokens': 0, 'total_tokens': 0},
            },
        )

    def do_GET(self):
        if self.path.rstrip('/') == '/healthz':
            self.send_json(200, {'ok': True})
            return
        self.send_error_json(404, 'not found: ' + self.path, 'not_found')

    def do_POST(self):
        started = time.time()
        path = self.path.split('?', 1)[0].rstrip('/')
        if path != '/v1/chat/completions':
            self.send_error_json(404, 'not found: ' + self.path, 'not_found')
            return
        # The Authorization header is deliberately ignored.

        try:
            length = int(self.headers.get('Content-Length') or '0')
        except ValueError:
            length = 0
        raw = self.rfile.read(length) if length > 0 else b''
        try:
            body = json.loads(raw.decode('utf-8'))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            log('400 bad request: %s' % error)
            self.send_error_json(400, 'invalid JSON body: %s' % error, 'invalid_request_error')
            return

        messages = body.get('messages')
        if not isinstance(messages, list) or not messages:
            log('400 bad request: messages is not a non-empty list')
            self.send_error_json(400, 'messages must be a non-empty list', 'invalid_request_error')
            return
        model = body.get('model')
        if not isinstance(model, str) or model.strip() == '':
            model = DEFAULT_MODEL
        model = model.strip()
        prompt = flatten_messages(messages)
        if prompt.strip() == '':
            log('400 bad request: empty prompt')
            self.send_error_json(400, 'messages contain no text', 'invalid_request_error')
            return

        prompt_bytes = len(prompt.encode('utf-8'))
        try:
            text = run_codex(prompt, model)
        except RuntimeError as error:
            elapsed = time.time() - started
            reason = str(error)
            status = 504 if 'did not finish within' in reason else 502
            log(
                '%d %.1fs prompt=%dB output=0B model=%s reason=%s'
                % (status, elapsed, prompt_bytes, model, reason[:200])
            )
            self.send_error_json(status, reason, 'codex_exec_error')
            return

        elapsed = time.time() - started
        log(
            '200 %.1fs prompt=%dB output=%dB model=%s'
            % (elapsed, prompt_bytes, len(text.encode('utf-8')), model)
        )
        self.send_completion(model, text)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', default='127.0.0.1')
    parser.add_argument('--port', type=int, default=8766)
    args = parser.parse_args()

    server = ThreadingHTTPServer((args.host, args.port), Handler)
    server.daemon_threads = True
    log('listening on http://%s:%d/v1/chat/completions (model default %s)' % (args.host, args.port, DEFAULT_MODEL))

    def stop(signum, frame):
        log('signal %d, shutting down' % signum)
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        server.serve_forever(poll_interval=0.2)
    finally:
        server.server_close()
        log('stopped')
    return 0


if __name__ == '__main__':
    sys.exit(main())
