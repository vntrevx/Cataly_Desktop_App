#!/usr/bin/env python3
"""Real Tern panes, private TSP peers: check-tern-chat.py BUNDLE --scale."""

from concurrent.futures import ThreadPoolExecutor
import json
import socket
import subprocess
import time

from control_session import EDITOR, RECORD


# A cold board can spend two reads per 900 ms sweep tick on these peers.
ROTATION = 18
DRAFT = '가 프로젝트에만 남길 초안'
REQUEST = '나 프로젝트 단일 전달'
DUPLICATE = '한글 중복 응답'


def wait_for(description, sample, ready, timeout=6):
    deadline = time.monotonic() + timeout
    while True:
        value = sample()
        if ready(value):
            return value
        if time.monotonic() >= deadline:
            raise AssertionError(f'Timed out waiting for {description}: {value}')
        time.sleep(.1)


def open_peers(cli, projects):
    def launch(project):
        return cli('new', 'tab', '--cwd', project, '--', project.parent / 'omp')

    # Tern commits concurrent layout edits. Each one creates a real tab and
    # starts the absolute staged executable through the isolated login shell.
    with ThreadPoolExecutor(max_workers=4) as pool:
        created = list(pool.map(launch, projects))
    session, = {item['session'] for item in created}
    panes = {item['block']: project for item, project in zip(created, projects)}
    if len(panes) != 32 or len({item['tab'] for item in created}) != 32:
        raise AssertionError(f'Expected 32 independent agent tabs: {created}')
    return session, panes


def inventory(cli, session, panes, scratch):
    tree = cli('ls')
    current, = (s for s in tree['sessions'] if s['shown'])
    command = str(scratch / 'omp')
    live = {b['id']: b['cwd'] for tab in current['tabs'] for b in tab['blocks']
            if b['command'] == command and b['live'] and b['exited'] is None and not b['hibernated']}
    if current['id'] != session or live != {pane: str(path) for pane, path in panes.items()}:
        raise AssertionError(f'The original agent panes did not survive in their session: {live}')


def peer_logs(scratch, panes):
    def collect():
        logs = {}
        for path in scratch.glob('*/.cataly-offline-omp-*.count'):
            lines = path.read_text().splitlines()
            if len(lines) < 2:
                return {}
            pane = int(lines[1].removeprefix('ready '))
            if lines[0] != 'invocation' or pane in logs or panes.get(pane) != path.parent:
                raise AssertionError(f'Unexpected OMP invocation: {path}: {lines}')
            logs[pane] = path
        return logs

    return wait_for('all private TSP handshakes', collect, lambda logs: logs.keys() == panes.keys())


def emit(log, event):
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
        sock.settimeout(5)
        sock.sendto(event, str(log.with_suffix('.sock')))


def observed(ctl, names):
    titles = sorted(names.values())
    wait_for('all 32 board titles', lambda: sorted(n['text'] for n in ctl('tree .halo .caption-title')['nodes']),
             lambda seen: seen == titles, ROTATION)


def idle(ctl):
    # The last-check clock changes on board snapshots, not on tree queries.
    # Wait for it to settle across two 900 ms ticks plus clock rounding. A
    # leftover cold rotation must not mask a missed background content hint.
    previous, since = None, None

    def settled(stamp):
        nonlocal previous, since
        now = time.monotonic()
        if stamp != previous:
            previous, since = stamp, now
        return stamp.startswith('확인 ') and ':' in stamp and now - since >= 2.2

    wait_for('the idle board to stop polling', lambda: ctl('tree .halo .connection')['nodes'][0]['text'],
             settled, ROTATION)


def board(ctl, expect, click, names):
    click('.navigation button:nth-child(3)')
    expect('.live-board .map')
    observed(ctl, names)
    titles = sorted(names.values())
    ctl('key 0')
    x, y, width, height = expect('.live-board > .board')['rect']
    cards = ctl('tree .halo .caption')['nodes']
    sheets = ctl('tree .halo .board .sheet')['nodes']
    if (len(cards) != 32 or sorted(s['title'] for s in sheets) != titles
            or ctl('tree .halo .caption .dot.idle')['count'] != 32):
        raise AssertionError(f'Expected exactly 32 idle agents on the fitted board: {cards}')
    centers = set()
    for card in cards:
        left, top, w, h = card['rect']
        cx, cy = left + w / 2, top + h / 2
        if not (x < cx < x + width and y < cy < y + height) or (cx, cy) in centers:
            raise AssertionError(f'Fitted agent outside the board or hidden under another: {card}')
        centers.add((cx, cy))


def history(ctl, expect, click, enter, pane, title, log):
    questions = [f'기록 요청 {i:02}' for i in range(1, 24)] + [title]
    answers = [DUPLICATE if i in (4, 18) else f'기록 응답 {i:02}' for i in range(1, 24)] + [f'응답 {pane}번']

    expected = [item for pair in zip(questions, answers) for item in zip(('question', 'prose'), pair)]

    def messages(first=0):
        rows = ctl('tree .halo .transcript :is(.question,.prose)')['nodes']
        seen = [('question' if 'question' in n['class'].split() else 'prose', n['text']) for n in rows]
        if seen != expected[first * 2:]:
            raise AssertionError(f'Wrong loaded transcript from {first}: {seen}')
        expect(EDITOR, value=DRAFT)

    def copy_question(index, text):
        click(f'.outgoing:nth-child({2 * index + 1}) .copy-message')
        click(EDITOR)
        ctl('key Meta+a')
        ctl('key Meta+v')
        expect(EDITOR, value=text)
        enter(EDITOR, DRAFT)

    def search(query):
        ctl('key Control+k')
        if not expect('.search-query').get('focused'):
            raise AssertionError('Search did not take focus')
        ctl('commit ' + json.dumps(query, ensure_ascii=False))
        expect('.search-query', value=query)

    messages(18)
    search(questions[0])
    expect('.desk-empty', '일치하는 작업이나 메시지가 없어요')
    ctl('key Escape')
    for first in (18, 12, 6):
        click('.older-messages:not([disabled])')
        expect('.outgoing', questions[first - 6])
        messages(first - 6)
        _, top, _, height = expect('.transcript')['rect']
        _, y, _, h = expect('.outgoing', questions[first])['rect']
        if not top - 1 <= y < top + min(height, h):
            raise AssertionError(f'Older messages lost the previous first row: {first}, {y} vs {top}')
    expect('.older-messages', absent=True)

    # Copy a previously anchored row, not the new row at its old index.
    copy_question(6, questions[6])
    click('.navigation button:nth-child(1)')
    expect('.home .task-row')
    expect('.transcript', absent=True)
    click('.navigation button:nth-child(2)')
    expect('.choices .chosen', title)
    expect('.outgoing', questions[0])
    expect('.older-messages', absent=True)
    messages()
    copy_question(0, questions[0])
    for query, selector, role, index in ((DUPLICATE, '.search-message:last-child', '.answer', 17),
                                         (DUPLICATE, '.search-message', '.answer', 3),
                                         (questions[0], '.search-message', '.outgoing', 0)):
        search(query)
        expect('.desk-count', '검색 결과 2개' if query == DUPLICATE else '검색 결과 1개')
        click(selector)
        expect('.desk-dialog', absent=True)
        rows = ctl('tree .halo .transcript ' + role)['nodes']
        if not rows[index].get('focused'):
            raise AssertionError(f'Search jumped to the wrong occurrence: {query} {index}')
        _, y, _, h = rows[index]['rect']
        _, top, _, height = expect('.transcript')['rect']
        if not top <= y + h / 2 <= top + height:
            raise AssertionError(f'Search left the focused message off screen: {rows[index]}')
    messages()

    # An external turn starts with only a prompt. Its streamed answer must
    # evict one more row immediately, before idle triggers a full reread.
    next_title = f'후속{pane}번'
    emit(log, b'advance')
    expect('.chat-state .dot.working')
    expect('.outgoing', next_title)
    expected = expected[1:] + [('question', next_title)]
    messages()
    emit(log, b'stream')
    expect('.answer .prose', '후속 응답 작성 중')
    expected = expected[1:] + [('prose', '후속 응답 작성 중')]
    messages()
    expect('.chat-state .dot.working')
    copy_question(0, questions[1])
    emit(log, b'finish')
    expect('.answer .prose', '후속 응답 완료')
    expect('.chat-form .send:not([disabled])')
    expected[-1] = ('prose', '후속 응답 완료')
    messages()
    expect('.older-messages', absent=True)
    copy_question(6, questions[7])
    search(questions[0])
    expect('.desk-empty', '일치하는 작업이나 메시지가 없어요')
    ctl('key Escape')
    expect(EDITOR, value=DRAFT)
    return next_title


def check_scale(project, env, ctl, expect, click, enter, checkpoint, reconnect):
    scratch = project.parent
    other = scratch / '나 프로젝트'

    def cli(command, *args):
        return json.loads(subprocess.check_output([scratch / 'cataly', command, '--json', *args],
                                                  cwd=scratch, env=env, timeout=6))

    ctl('size 1220 860 1')
    checkpoint('ready')
    session, panes = open_peers(cli, [project, other] * 16)
    logs = peer_logs(scratch, panes)
    inventory(cli, session, panes, scratch)
    checkpoint('peers32')
    names = {pane: f'병렬{pane}번' for pane in panes}
    expect('.home .task-row', timeout=ROTATION)
    # Hold concurrent turns until even the least recently read pane has
    # shown new content. A process count alone would miss stalled UI work.
    for log in logs.values():
        emit(log, b'busy')
    click('.navigation button:nth-child(3)')
    observed(ctl, {pane: f'실행{pane}번' for pane in panes})
    wait_for('32 running conversations', lambda: ctl('tree .halo .caption .dot.working')['count'],
             lambda count: count == len(panes))
    checkpoint('working32')
    for log in logs.values():
        emit(log, b'idle')
    click('.navigation button:nth-child(1)')
    board(ctl, expect, click, names)
    idle(ctl)
    checkpoint('board32')
    focus = ctl('state')['focused']['id']
    background = [i for i in panes if panes[i] == project and i != focus]
    a = background[0]
    b = next(i for i in panes if panes[i] == other and i != focus)

    def effects(sent=False):
        if peer_logs(scratch, panes) != logs:
            raise AssertionError('A peer restarted or was replaced')
        for pane, log in logs.items():
            writes = [json.loads(line) for line in log.read_text().splitlines()[2:]]
            expected = [['send', 1, True, REQUEST]] if sent and pane == b else []
            if writes != expected:
                raise AssertionError(f'Unexpected consumer effects at pane {pane}: {writes} != {expected}')
        if (scratch / 'speech-attempt').exists():
            raise AssertionError('Speech started without an explicit request')

    def select(pane, draft=''):
        choice = f'.choices .flat[title="{names[pane]}"]'
        expect(choice)
        ctl('click ' + json.dumps(choice, ensure_ascii=False))
        expect(choice + '.chosen')
        expect('.chat-project-path', str(panes[pane]))
        expect('.outgoing', names[pane])
        expect('.answer .prose', f'응답 {pane}번')
        expect(EDITOR, value=draft)

    # Burst well beyond a single four-read snapshot. No UI commands between
    # releases, state transitions, focus changes or manual refreshes.
    for pane in background:
        emit(logs[pane], b'history' if pane == a else b'revise')
        names[pane] = f'기록{pane}번'
    observed(ctl, names)
    idle(ctl)
    click('.navigation button:nth-child(2)')
    select(a)
    enter(EDITOR, DRAFT)
    names[a] = history(ctl, expect, click, enter, a, names[a], logs[a])
    expect('.choices .chosen', names[a])
    checkpoint('history48')
    select(b)
    expect('.older-messages', absent=True)
    enter(EDITOR, REQUEST)
    select(a, DRAFT)
    expect('.answer .prose', '후속 응답 완료')
    select(b, REQUEST)
    if ctl('state')['focused']['id'] != focus:
        raise AssertionError('Changing conversations moved native project focus')
    effects()
    checkpoint('switched')

    click('.chat-form .send:not([disabled])')
    expect(RECORD, (REQUEST, '확인 중'))
    wait_for('one delivery', lambda: logs[b].read_text().splitlines(), lambda lines: len(lines) > 2)
    effects(sent=True)
    enter(EDITOR, '끊긴 대화에만 남길 초안')
    emit(logs[b], b'replace')
    names[b] = f'교체{b}번'
    expect(RECORD, (REQUEST, '미확인'))
    expect('.chat-state', '연결 확인 필요')
    click('.chat-recheck')
    expect(RECORD, (REQUEST, '미확인'))
    expect('.chat-form .send[disabled]')
    expect(EDITOR, value='끊긴 대화에만 남길 초안')
    expect('.outgoing', names[b], absent=True)
    effects(sent=True)
    checkpoint('lost')

    reconnect()
    checkpoint('reconnected')
    ctl('size 1220 860 1')
    inventory(cli, session, panes, scratch)
    expect('.home .task-row', timeout=ROTATION)
    board(ctl, expect, click, names)
    click('.navigation button:nth-child(2)')
    select(a)
    expect('.answer .prose', '후속 응답 완료')
    expect('.older-messages:not([disabled])')
    select(b)
    expect('.outgoing', REQUEST, absent=True)
    expect(RECORD, absent=True)
    board(ctl, expect, click, names)
    idle(ctl)
    effects(sent=True)
    checkpoint('restored32')
    print('PASS: 32 concurrent TSP panes, two projects, background revisions, 48-message history, '
          'isolated drafts, lost delivery and window reconnect without replay')
