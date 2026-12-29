"""A loopback streaming fixture for ./test. No credentials or inference."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import sys
import time


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers['Content-Length']))
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        for delta in [{'role': 'assistant', 'content': '**Pong'}, {'content': ' 🌊**'}, {}]:
            packet = dict(id='local', object='chat.completion.chunk', model='echo',
                          created=int(time.time()), choices=[dict(index=0, delta=delta,
                          finish_reason=None if delta else 'stop')])
            self.wfile.write(f'data: {json.dumps(packet)}\n\n'.encode())
            self.wfile.flush()
            time.sleep(0.4)
        self.wfile.write(b'data: [DONE]\n\n')


server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
config = {'providers': {'fixture': {'apiKey': 'dummy', 'api': 'openai-completions',
          'baseUrl': f'http://127.0.0.1:{server.server_port}/v1', 'models': [{'id': 'echo'}]}}}
Path(sys.argv[1], 'models.json').write_text(json.dumps(config))
server.serve_forever()
