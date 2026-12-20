#!/usr/bin/env python3
"""xvfb-run -a python3 scripts/check-tern-chat.py target/Cataly

Exercise the native workspace against a local TSP peer, never a provider.
The installation supplies only the launcher and binaries; use the source UI.
"""

import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time


HERE = Path(__file__).resolve().parent


def stage(bundle, scratch):
    workspace = scratch / 'workspace'
    workspace.mkdir()
    shutil.copy(bundle / 'cataly', scratch)
    (scratch / 'lib').symlink_to(bundle / 'lib')
    (workspace / 'bin').symlink_to(bundle / 'workspace/bin')
    peer = scratch / 'omp'
    shutil.copy(HERE / 'fixtures/omp', peer)
    peer.chmod(0o700)
    # Tern starts a login shell: relying on PATH could dispatch a real prompt.
    # Generate a private copy with an absolute, fixed test executable instead.
    source = HERE.parent / 'tern/cataly'
    command = 'local COMMAND = "omp"'
    chat = (source / 'chat.luau').read_text()
    if chat.count(command) != 1:
        raise RuntimeError('Cannot safely bind the offline agent executable')
    chat = chat.replace(command, f'local COMMAND = "{peer}"')
    # Exercise a late acknowledgement without a two-minute test.
    (workspace / 'chat.luau').write_text(chat.replace('local QUEUE_MS = 120000', 'local QUEUE_MS = 100'))
    for path in source.iterdir():
        if path.is_file() and path.name != 'chat.luau':
            shutil.copy(path, workspace)
    for name in ('home', 'project', 'runtime'):
        (scratch / name).mkdir(mode=0o700)


def exercise(scratch):
    project, control = scratch / 'project', scratch / 'control.sock'
    profile = scratch / 'profile'
    env = {k: os.environ[k] for k in ('DISPLAY', 'XAUTHORITY') if k in os.environ}
    env.update(HOME=str(scratch / 'home'), XDG_RUNTIME_DIR=str(scratch / 'runtime'),
               DBUS_SESSION_BUS_ADDRESS=f'unix:path={scratch}/no-bus', SHELL='/bin/sh',
               LANG='C.UTF-8', PATH=f'{scratch}:/usr/bin:/bin', STENCIL_GPU='cpu',
               TERN_AUTH_URL='http://127.0.0.1:1', TERN_BUILD_URL='http://127.0.0.1:1',
               CATALY_PROFILE=str(profile))
    app = scratch / 'cataly'

    def ctl(line):
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(5)
            sock.connect(str(control))
            sock.sendall((line + '\n').encode())
            result = json.loads(sock.makefile('rb').readline())
        if not result.get('ok'):
            raise RuntimeError(f'{line}: {result}')
        return result

    def expect(selector, text='', timeout=6, *, absent=False):
        deadline = time.monotonic() + timeout
        nodes = []
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise RuntimeError('Cataly closed unexpectedly')
            if control.is_socket():
                nodes = ctl('tree .halo ' + selector)['nodes']
                if absent:
                    if not nodes:
                        return
                else:
                    for node in nodes:
                        if text in node.get('text', ''):
                            return node
            time.sleep(.05)
        if absent:
            raise AssertionError(f'Still visible {selector}: {nodes}')
        raise AssertionError(f'Missing {selector} {text}: {nodes}')

    def panes():
        state = ctl('state')
        return [t['panes'] for t in state['tabs']], state['focused']['id']

    def deliveries(*turns, config=()):
        counts = [p.read_text().splitlines() for p in project.glob('.cataly-offline-omp-*.count')]
        expected = [['invocation'] + ['read'] * n for n in turns]
        if config:
            expected[-1].extend(config)
        if sorted(counts) != sorted(expected):
            raise AssertionError(f'Expected deliveries {expected}: {counts}')

    process = subprocess.Popen([app, '--control', control, project], cwd=scratch, env=env)
    try:
        expect('.empty .primary', timeout=12)
        before = panes()
        ctl('click .empty .primary')
        if not expect('.compose .message').get('focused'):
            raise AssertionError('Typing would not reach the Cataly composer')
        ctl('key Control+Enter')
        ctl('commit "첫 질문"')
        ctl('key Enter')
        ctl('commit "두 번째 줄"')
        ctl('key Escape')
        expect('.home .empty')
        if panes() != before:
            raise AssertionError('Opening or editing a draft changed the native tabs')
        deliveries()
        ctl('click .empty .primary')
        if expect('.compose .message')['value'] != '첫 질문\n두 번째 줄':
            raise AssertionError('The draft was not restored')
        ctl('click .chat-form .send')
        ctl('key Control+Enter')
        expect('.answer .prose', 'turn 1: started.')
        expect('.outgoing', '첫 질문 두 번째 줄')
        expect('.answer .prose', 'turn 1: streaming.')
        expect('.answer .prose', 'turn 1: complete.')
        deliveries(1)
        ctl('commit "hold"')
        ctl('key Control+Enter')
        expect('.answer .prose', 'turn 2: holding.')
        ctl('click .threads > .flat')
        expect('.compose .message')
        ctl('commit "delayed"')
        ctl('click .choices .flat')
        expect('.chat-form .stop')
        if expect('.message')['value']:
            raise AssertionError('A draft was moved between conversations')
        ctl('click .chat-form .stop')
        expect('.answer .prose', 'turn 2: cancelled.')
        if not expect('.message').get('focused'):
            raise AssertionError('The composer lost focus after interrupt')
        ctl('size 720 600 1')
        ctl('commit ' + json.dumps('가' * 1365 + 'a', ensure_ascii=False))
        if expect('.chat-form .send').get('disabled'):
            raise AssertionError('A 4096-byte message should fit')
        ctl('commit "나"')
        expect('.send-hint', '4 KiB')
        ctl('key Control+Enter')
        _, y, _, height = expect('.chat-form')['rect']
        if y < 0 or y + height > ctl('state')['viewport'][1]:
            raise AssertionError('A long draft pushed the composer outside the window')
        deliveries(2)
        ctl('click .threads > .flat')
        if expect('.compose .message')['value'] != 'delayed':
            raise AssertionError('An unrelated follow-up changed the new conversation draft')
        ctl('key Control+Enter')
        expect('.chat-state', '전달 여부 미확인')
        ctl('key Escape')
        expect('.home .task-row')
        ctl('click .compact-nav button:nth-child(2)')
        expect('.answer .prose', 'turn 1: complete.')
        prompts = ctl('tree .halo .outgoing')['nodes']
        if len(prompts) != 1 or prompts[0]['text'] != 'delayed' or ctl('tree .halo .unconfirmed')['nodes']:
            raise AssertionError(f'A late receipt was lost or displayed twice: {prompts}')
        deliveries(2, 1)
        # Some commands are consumed without ever entering the transcript.
        # On confirmed idle, report uncertainty but allow a new explicit turn.
        ctl('commit "noecho"')
        ctl('key Control+Enter')
        expect('.chat-state', '전달 여부 미확인')
        ctl('commit "hold"')
        expect('.chat-form .send:not([disabled])')
        expect('.chat-page .notice', '전달 여부')
        deliveries(2, 2)
        ctl('click .chat-form .send')
        expect('.answer .prose', 'turn 3: holding.')
        ctl('click .chat-form .stop')
        expect('.answer .prose', 'turn 3: cancelled.')
        deliveries(2, 3)

        # Highlighting and dismissing a confirmation must not commit a model
        # or send the draft to the fixture's provider path.
        expect('.model-name:not([disabled])', 'Cataly-Offline')
        draft = '설정을 열어도 남는 초안'
        ctl('click .chat-form .message')
        ctl('commit ' + json.dumps(draft, ensure_ascii=False))
        ctl('click .model-name')
        expect('.picker-row:nth-child(1) .picker-row-name', 'Cataly-Offline')
        expect('.picker-row:nth-child(2) .picker-row-name', 'Cataly-Oak')
        ctl('click .picker-row:nth-child(2)')
        expect('.picker-row.picker-selected .picker-row-name', 'Cataly-Oak')
        ctl('click .picker-action.picker-primary')
        expect('.picker-confirm', 'Cataly-Oak')
        ctl('click .picker-confirm .picker-action:not(.picker-apply)')
        expect('.picker-confirm', absent=True)
        expect('.model-name', 'Cataly-Offline')
        ctl('click .picker-row.picker-selected')
        expect('.picker-confirm', 'Cataly-Oak')
        ctl('click .picker-confirm .picker-apply')
        expect('.picker-sheet', absent=True)
        expect('.model-name', 'Cataly-Oak')
        if expect('.chat-form .message')['value'] != draft:
            raise AssertionError('Changing the model lost the draft')

        expect('.agent-settings:not([disabled])')
        ctl('click .agent-settings')
        expect('.picker-row-name', 'maple')
        expect('.picker-action', '비활성화')
        ctl('click .picker-action')
        expect('.picker-confirm', 'maple')
        ctl('key Escape')
        expect('.picker-confirm', absent=True)
        expect('.picker-action', '비활성화')
        ctl('click .picker-action')
        expect('.picker-confirm', 'maple')
        ctl('click .picker-confirm .picker-apply')
        expect('.picker-row', '비활성')
        ctl('key Escape')
        expect('.picker-sheet', absent=True)
        expect('.model-name', 'Cataly-Oak')
        if expect('.chat-form .message')['value'] != draft:
            raise AssertionError('Agent settings changed the draft')
        deliveries(2, 3, config=('models-open', 'models-select', 'models-activate',
                                 'agents-open', 'agents-toggle', 'agents-close'))
        print('PASS: draft only, Escape, multiline, single start, streaming, follow-up, interrupt, '
              'reselect, 4 KiB, compact layout, late receipt, idle without echo, model and agent pickers')
    finally:
        try:
            if process.poll() is None and control.is_socket():
                ctl('quit')
                process.wait(timeout=5)
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
            if (profile / 'daemon.sock').is_socket():
                subprocess.run([app, 'daemon', 'stop', '--socket', profile / 'daemon.sock'],
                               cwd=scratch, env=env, check=True, timeout=6)


if __name__ == '__main__':
    if len(sys.argv) != 2 or not os.environ.get('DISPLAY'):
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory(prefix='cataly-chat-', dir='/tmp') as folder:
        stage(Path(sys.argv[1]).resolve(), Path(folder))
        exercise(Path(folder))
