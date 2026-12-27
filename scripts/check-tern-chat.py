#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = []
# ///

# ─── How to run ───
# xvfb-run -a python3 -I scripts/check-tern-chat.py [--bundled] target/Cataly [--voice | --control | --scale]
# ──────────────────

"""xvfb-run -a python3 -I scripts/check-tern-chat.py [--bundled] target/Cataly [--voice | --control | --scale]

Exercise the native workspace against a local TSP peer, never a provider.
Use the source UI by default, or the installed workspace with --bundled.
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
ATTACH_DRAFT = '첨부 검토'
PLAIN_VIEW = '.results-toolbar .results-actions button:nth-child(2)'


def quoted(text):
    return json.dumps(str(text), ensure_ascii=False)


def stage(bundle, scratch, control_only=False, *, bundled=False, scale=False):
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
    source = bundle / 'workspace' if bundled else HERE.parent / 'tern/cataly'
    command = 'local COMMAND = "omp"'
    chat = (source / 'chat.luau').read_text()
    if chat.count(command) != 1:
        raise RuntimeError('Cannot safely bind the offline agent executable')
    chat = chat.replace(command, f'local COMMAND = "{peer}"')
    # Exercise a late acknowledgement without a two-minute test.
    if not control_only and not scale:
        chat = chat.replace('local QUEUE_MS = 120000', 'local QUEUE_MS = 100')
    (workspace / 'chat.luau').write_text(chat)
    for path in source.iterdir():
        if path.is_file() and path.name != 'chat.luau':
            if path.name == 'voice.luau' and not scale:
                (workspace / path.name).write_text(path.read_text().replace('local TIMEOUT = 8000', 'local TIMEOUT = 1500'))
            else:
                shutil.copy(path, workspace)
    for name in ('home', 'project', 'runtime', 'tmp', '가 프로젝트', '나 프로젝트'):
        (scratch / name).mkdir(mode=0o700)

    # Tern rebuilds its pane environment from passwd and probes the login
    # shell. $HOME on the launcher alone doesn't isolate either of those
    # shells. Keep the real PTYs and shell commands, but skip startup files.
    # In the clean Linux control run, sample each shell before its exports.
    # Save only the role, grep status and parent PID, never environment values.
    probe = ''
    if control_only and sys.platform == 'linux':
        probe = (
            'if [ -n "$TERN_PANE" ] || [ "$1" = -l ]; then\n'
            '    role=login\n'
            '    if [ -n "$TERN_PANE" ]; then role=pane; fi\n'
            '    /usr/bin/grep -ziq "^MIMALLOC_" /proc/$$/environ\n'
            f'    printf "%s %s %s\\n" "$role" "$?" "$PPID" >> {quoted(scratch / "shell-checks")}\n'
            'fi\n'
        )
    shell = scratch / 'sh'
    shell.write_text(
        '#!/bin/sh\n'
        f'{probe}'
        f'export HOME={quoted(scratch / "home")} TMPDIR={quoted(scratch / "tmp")}\n'
        'export ZDOTDIR="$HOME" XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share"\n'
        'export XDG_STATE_HOME="$HOME/.local/state" XDG_CACHE_HOME="$HOME/.cache" LANG=C.UTF-8\n'
        f'export PATH={quoted(f"{scratch}:/usr/bin:/bin")}\n'
        'unset ENV BASH_ENV HISTFILE\n'
        'if [ "$1" = -l ]; then shift; fi\n'
        'exec /bin/sh "$@"\n'
    )
    shell.chmod(0o700)


def check_allocator_environment(scratch, window_pid):
    roles = set()
    daemons = set()
    for line in (scratch / 'shell-checks').read_text().splitlines():
        role, status, parent = line.split()
        if status == '0':
            raise AssertionError(f'Mimalloc environment reached the {role} shell')
        if status != '1':
            raise AssertionError(f'Could not inspect the {role} shell environment')
        roles.add(role)
        if role == 'pane':
            daemons.add(int(parent))
    if roles != {'login', 'pane'}:
        raise AssertionError('Expected both login and pane shell environment observations')

    # The isolated daemon spawns the PTYs directly. Only inspect this bundle's
    # processes, while the private session is still running.
    daemon_pid, = daemons
    if daemon_pid == window_pid or not Path(f'/proc/{daemon_pid}/exe').samefile(scratch / 'lib/tern'):
        raise AssertionError('Could not identify the private pane daemon')
    for role, pid in (('window', window_pid), ('daemon', daemon_pid)):
        entries = Path(f'/proc/{pid}/environ').read_bytes().split(b'\0')
        if any(entry[:9].upper() == b'MIMALLOC_' for entry in entries):
            raise AssertionError(f'Mimalloc environment reached the {role}')


def controls(ctl, expect):
    def click(selector):
        expect(selector)
        ctl('click ' + selector)

    def enter(selector, text):
        click(selector)
        # The control harness uses Meta for synthetic text-editing commands.
        ctl('key Meta+a')
        ctl('commit ' + quoted(text))
        expect(selector, value=str(text))

    return click, enter


def choose_draft(ctl, expect, match, draft):
    expect('.search-draft', match)
    ctl('click .search-draft')
    expect('.desk-dialog', absent=True)
    expect('.review', absent=True)
    if not expect('.chat-form .message', value=draft).get('focused'):
        raise AssertionError('Selecting the draft did not return focus to its composer')


def pinned_file(expect, filename):
    expect(f'.review .file-row.chosen[title="{filename}"]')
    expect('.review .file-info', filename)
    expect('.review .document .preview')
    expect('.review .pin-path', filename)


def review_file(ctl, expect, filename, *, resume=False):
    ctl('click .compact-nav button:nth-child(4)')
    expect('.project .primary', '검토 계속' if resume else '파일 검토')
    ctl('click .project .primary')
    if not resume:
        file = f'.review .file-row[title="{filename}"]:not([disabled])'
        expect(file, filename)
        ctl('click ' + quoted(file))
        expect('.review .file-info', filename)
        expect('.review .file-info .primary', '현재 파일을 기준으로')
        ctl('click .review .file-info .primary')
    pinned_file(expect, filename)


def check_desktop(scratch, ctl, expect, panes, deliveries):
    project_a, project_b = scratch / '가 프로젝트', scratch / '나 프로젝트'
    file_a, file_b = project_a / '처음 메모.txt', project_b / '검토 자료 한글.txt'
    for file in (file_a, file_b):
        file.write_text('Offline attachment fixture.\n', encoding='utf-8')

    editor, dialog = '.chat-form .message', '.desk-dialog'
    click, enter = controls(ctl, expect)

    def open_project(path):
        click('.project-open:not([disabled])')
        enter('.project-path', path)
        click('.project-apply:not([disabled])')
        expect(dialog, absent=True)
        expect('.review', absent=True)
        label = expect('.chat-project-path', str(path))
        if label['text'] != str(path) or label.get('title') != str(path):
            raise AssertionError(f'Composer lost the full project path or tooltip: {label}')
        if ctl('state')['focused']['cwd'] != str(path):
            raise AssertionError(f'Native pane did not enter {path}')

    def open_preview(payload):
        click(editor)
        ctl('key Control+Enter')
        expect(dialog, '보낼 메시지 확인')
        node = expect('.preview-text')
        if node.get('value', node.get('text')) not in (payload, ' '.join(payload.split())):
            raise AssertionError(f'Preview does not match the draft and exact path references: {node}')

    def preview(draft, file):
        payload = f'{draft}\n@"{file}"'
        open_preview(payload)
        expect('.preview-send:not([disabled])')
        return payload

    child_title = '오프라인 하위 작업'

    def recap_child(badge):
        rows = '.results-recap-row'
        expect(rows, child_title)
        for i, node in enumerate(ctl('tree .halo ' + rows)['nodes'], 1):
            if child_title in node.get('text', ''):
                row = f'{rows}:nth-child({i})'
                expect(row + ' .results-badge', badge)
                click(row)
                expect('.results-title', child_title)
                return
        raise AssertionError('Child result disappeared before selection')

    ctl('size 720 800 1')
    ctl('reduce-motion on')
    open_project(project_a)
    a_panes = panes()
    expect(editor, value='')
    # The native tree exposes full text even when the painted label cuts
    # off the distinguishing folder name. Compare the two blank composers
    # at the same narrow width; only the last path segment differs.
    ctl('size 500 800 1')
    reference = ctl('shot project-a')['png']
    ctl('size 720 800 1')
    ctl('preedit "가"')
    ctl('commit "가 프로젝트의 초안"')
    draft_a = '가 프로젝트의 초안'
    expect(editor, value=draft_a)
    click('.attach-open')
    # Typed references are bounded in bytes, not characters. An invalid
    # entry must stay editable and cannot dismiss the sheet or add a chip.
    limit = '/' + '가' * 1363
    for invalid, issue in [
        ('relative', '/로 시작'),
        ('/bad"name', '따옴표'),
        ('/bad\\name', '역슬래시'),
        ('/bad\u0085name', '제어 문자'),
        (limit + 'x', '경로가 너무 길어요'),
    ]:
        enter('.attach-path', invalid)
        expect('.attach-apply[disabled]')
        expect('.desk-callout.desk-error', issue)
        expect('.attach-chip', absent=True)
    enter('.attach-path', limit)
    expect('.attach-apply:not([disabled])')
    expect('.desk-callout.desk-error', absent=True)
    ctl('key Meta+a')
    ctl('key Backspace')
    expect('.attach-path', value='')
    expect('.attach-apply[disabled]')
    expect('.desk-callout.desk-error', absent=True)
    enter('.attach-path', file_a)
    click('.attach-apply')
    expect(dialog, absent=True)
    expect('.attach-chip', file_a.name)

    open_project(project_b)
    b_panes = panes()
    if a_panes[1] == b_panes[1]:
        raise AssertionError('Opening a different project reused the previous shell')
    expect(editor, value='')
    expect('.attach-chip', absent=True)
    ctl('size 500 800 1')
    difference = ctl('compare project-b ' + quoted(reference))['report']
    if '.chat-project-path' not in difference:
        raise AssertionError(f'Compact composer paints indistinguishable project names: {difference}')
    ctl('size 720 800 1')
    ctl('reduce-motion off')
    enter(editor, ATTACH_DRAFT)
    ctl('drop .chat-form file ' + quoted(file_a) + ' move', rejected='drop: rejected at ')
    expect('.attach-chip', absent=True)
    expect(editor, value=ATTACH_DRAFT)
    ctl('drop .chat-form file ' + quoted(file_b))
    expect('.attach-chip', file_b.name)

    # This unsent conversation has no agent pane. Only its typed text
    # belongs in search, not another folder's draft or an attachment path.
    click('.chat-search')
    for excluded in (draft_a, file_b.name):
        enter('.search-query', excluded)
        expect('.desk-empty', '일치하는 작업이나 메시지가 없어요.')
        expect('.search-draft', absent=True)
    enter('.search-query', ATTACH_DRAFT)
    choose_draft(ctl, expect, ATTACH_DRAFT, ATTACH_DRAFT)
    expect('.compose .message', value=ATTACH_DRAFT)
    expect('.attach-chip', file_b.name)
    if panes() != b_panes:
        raise AssertionError('Searching an unsent draft started or changed a native pane')
    deliveries(folder=project_a)
    deliveries(folder=project_b)

    review_file(ctl, expect, file_b.name)
    click('.project-open:not([disabled])')
    enter('.project-path', file_b)  # An existing file is not a project folder.
    click('.project-apply:not([disabled])')
    expect('.desk-callout.desk-error', '폴더')
    pinned_file(expect, file_b.name)
    ctl('key Escape')
    expect(dialog, absent=True)
    pinned_file(expect, file_b.name)
    if panes() != b_panes:
        raise AssertionError('An invalid or cancelled project change left the review pane')

    open_project(project_a)
    if panes() != (b_panes[0], a_panes[1]):
        raise AssertionError('Returning to a project created a duplicate pane')
    expect(editor, value=draft_a)
    expect('.attach-chip', file_a.name)
    ctl('click .compact-nav button:nth-child(4)')
    expect('.project .primary', '파일 검토')
    ctl('click .project .primary')
    expect('.review .file-row', file_a.name)
    expect('.review .pin-path', absent=True)
    ctl('click .compact-nav button:nth-child(2)')
    expect(editor, value=draft_a)
    payload = preview(draft_a, file_a)
    ctl('key Escape')
    expect(dialog, absent=True)
    expect(editor, value=draft_a)
    expect('.attach-chip', file_a.name)
    deliveries(folder=project_a)

    suffix_bytes = len(payload[len(draft_a):].encode())
    long_draft = 'x' * (4096 - suffix_bytes + 1)
    enter(editor, long_draft[:-1])
    expect('.chat-form .send:not([disabled])')
    enter(editor, long_draft)
    expect('.chat-form .send[disabled]')
    expect('.send-hint', '4 KiB')
    ctl('key Control+Enter')
    expect(dialog, absent=True)
    click('.attach-remove')
    expect('.attach-chip', absent=True)
    expect('.chat-form .send:not([disabled])')
    expect(editor, value=long_draft)
    deliveries(folder=project_a)

    open_project(project_b)
    open_project(project_b)
    if panes() != b_panes:
        raise AssertionError('Reopening a project changed its native identity')
    expect(editor, value=ATTACH_DRAFT)
    expect('.attach-chip', file_b.name)
    # Dropping the same file again must not add a second mention.
    ctl('drop .chat-form file ' + quoted(file_b))
    payload = preview(ATTACH_DRAFT, file_b)
    deliveries(folder=project_b)
    click('.preview-send')
    expect(dialog, absent=True)
    prompt = expect('.outgoing', file_b.name)['text']
    if prompt != ' '.join(payload.split()):
        raise AssertionError(f'Confirmed text was changed in transit: {prompt}')
    expect('.answer .prose', 'turn 1: complete.')
    expect('.attach-chip', absent=True)
    deliveries(1, folder=project_b)
    revision_socket, = project_b.glob('.cataly-offline-omp-*.sock')
    if revision_socket.with_suffix('.sent').read_text(encoding='utf-8') != payload:
        raise AssertionError('The peer received different whitespace or path bytes from the preview')

    owner_draft = '함께 남길 초안'
    enter(editor, owner_draft)
    owner_panes = panes()
    click('.settings-open')
    expect(dialog, '설정')
    expect('.notify-attention:not([disabled])', '확인이 필요한 작업')
    expect('.notify-finished:not([disabled])', '응답 완료')
    ctl('key Escape')
    expect(dialog, absent=True)

    ctl('key Control+k')
    expect(dialog, '검색')
    if not expect('.search-query').get('focused'):
        raise AssertionError('Keyboard search did not focus its input')
    ctl('commit "자료 한글"')
    expect('.search-result.search-message', '자료 한글')
    ctl('key Enter')
    expect('.search-query', value='자료 한글')
    click('.search-result.search-message')
    expect(dialog, absent=True)
    expect('.outgoing', file_b.name)
    expect(editor, value=owner_draft)
    ctl('key Control+k')
    enter('.search-query', '남길 초안')
    choose_draft(ctl, expect, '남길 초안', owner_draft)
    expect('.outgoing', file_b.name)
    if panes() != owner_panes:
        raise AssertionError('Settings or chat search changed the conversation identity')
    deliveries(1, folder=project_b)

    ctl('key Escape')
    recap_child('새 결과')
    expect('.results-native')
    slices = '.results-toolbar .results-actions button:nth-child(3)'
    click(PLAIN_VIEW)
    expect('.results-body .results-plain', '첫 번째 하위 결과.')
    click('.results-mark')
    expect('.results-mark', '검토함')
    ctl('key Escape')
    expect('.home')
    expect('.results-recap-row', child_title, absent=True)

    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as revisions:
        def emit(event):
            revisions.sendto(event, str(revision_socket))

        emit(b'changed')
        recap_child('다시 확인')
        click(PLAIN_VIEW)
        mentions = ('@"/tmp/cataly-reference-sentinel.txt"', '@/abs', '@~/x', '@./x')
        changed_slice = '바뀐 하위 결과. ' + ' '.join(mentions)
        revised = f'{changed_slice}\n\n두 번째 단락입니다.'
        expect('.results-body .results-plain', ' '.join(revised.split()))
        click('.results-copy')
        click(slices)
        click('.results-slice-row')
        expect('.results-slice-body .results-plain', changed_slice)
        feedback = '.results-slice-body .results-actions button:nth-of-type(2)'
        expect(feedback, '인용해 피드백 쓰기')
        ctl('click ' + feedback)
        neutralized = changed_slice.replace('@', '＠')
        feedback_draft = expect(editor, value_parts=(owner_draft, 'maple', neutralized))['value']
        if any(mention in feedback_draft for mention in mentions):
            raise AssertionError(f'Feedback contains an active file mention: {feedback_draft}')
        if panes() != owner_panes:
            raise AssertionError('Feedback opened a different owner pane')
        deliveries(1, folder=project_b)

        click(editor)
        ctl('key Meta+a')
        ctl('key Meta+v')
        expect(editor, value=revised)
        open_preview(revised)
        deliveries(1, folder=project_b)
        ctl('key Escape')
        expect(dialog, absent=True)
        expect(editor, value=revised)
        deliveries(1, folder=project_b)
        ctl('key Escape')
        expect('.home')
        recap_child('다시 확인')
        emit(b'partial')
        expect('.results-notice', '일부 기록만 관측됐어요.')
        expect('.results-mark', absent=True)
        click(slices)
        click('.results-slice-row')
        expect(feedback, absent=True)
        ctl('key Escape')
        expect('.home')
        expect('.results-recap-row', child_title, absent=True)
        check_review_and_history(ctl, expect, panes, emit, file_b.name, revised, child_title)
        check_live_board(ctl, expect, panes, emit, child_title)

    deliveries(folder=project_a)
    deliveries(1, folder=project_b)

    voice_project = scratch / '음성 검증'
    voice_project.mkdir()
    open_project(voice_project)
    check_voice(voice_project, ctl, expect, panes, deliveries, click, enter)


def check_voice(project, ctl, expect, panes, deliveries, click, enter):
    editor, sheet = '.chat-form .message', '.voice-sheet'
    draft = '보내지 않은 원문'
    spoken = '받아쓴 문장 @검토'
    mode, trace = project / '.voice-case', project / '.voice-events'
    before = panes()
    expected = []

    def events(*actions):
        expected.extend(actions)
        got = trace.read_text().splitlines() if trace.exists() else []
        if got != expected:
            raise AssertionError(f'Unexpected voice dispatches: {got} != {expected}')

    def dismiss():
        ctl('key Escape')
        expect(sheet, absent=True)

    def record():
        click('.voice-open')
        click('.voice-dictate')
        expect('.voice-orb.level-4')
        expect('.voice-add', absent=True)
        if expect('.voice-text')['text'] != '발화 미리보기':
            raise AssertionError('A preview was appended or a different capture was accepted')

    # Opening the disclosure is inert, even through the composer command.
    enter(editor, '/live')
    ctl('key Control+Enter')
    expect(sheet, '비용')
    dismiss()
    expect(editor, value='')
    events()
    for text in ('/live:argument', '\u3000/live\u00a0extra', 'LIVE'):
        enter(editor, text)
        ctl('key Control+Enter')
        expect('.chat-page .notice', '마이크 버튼')
        expect(editor, value=text)
        deliveries(folder=project)
    enter(editor, draft)
    file = project / '유지.txt'
    file.write_text('offline')
    ctl('drop .chat-form file ' + quoted(file))
    expect('.attach-chip', file.name)

    def untouched():
        expect(editor, value=draft)
        expect('.attach-chip', file.name)
        deliveries(folder=project)

    # A disclosure can be dismissed without even spawning an RPC worker.
    click('.voice-open')
    expect(sheet, '비용')
    expect('.voice-dictate', '받아쓰기 시작')
    expect('.voice-live')
    dismiss()
    untouched()
    events()

    mode.write_text('disabled')
    click('.voice-open')
    click('.voice-dictate')
    expect(sheet, 'stt.enabled')
    expect(sheet, 'private diagnostic', absent=True)
    expect('.voice-stop', absent=True)
    expect('.voice-add', absent=True)
    dismiss()
    untouched()
    events('rpc', 'dictation_start')

    mode.write_text('no-model')
    click('.voice-open')
    click('.voice-dictate')
    expect(sheet, '/model')
    expect(sheet, 'private diagnostic', absent=True)
    dismiss()
    untouched()
    events('rpc')

    mode.write_text('pending')
    click('.voice-open')
    click('.voice-dictate')
    expect('.voice-text', '마이크 대기')
    dismiss()
    untouched()
    events('rpc', 'dictation_start')

    mode.write_text('')
    record()
    dismiss()
    untouched()
    events('rpc', 'dictation_start')

    record()
    click('.voice-stop')
    expect('.voice-add')
    dismiss()
    untouched()
    events('rpc', 'dictation_start', 'dictation_stop')

    mode.write_text('error')
    record()
    click('.voice-stop')
    expect(sheet, '마이크 권한')
    expect(sheet, 'private diagnostic', absent=True)
    expect('.voice-add', absent=True)
    dismiss()
    untouched()
    events('rpc', 'dictation_start', 'dictation_stop')

    mode.write_text('response-first')
    record()
    click('.voice-stop')
    expect('.voice-add')
    if expect('.voice-text', spoken)['text'] != spoken:
        raise AssertionError('Expected only the final transcript for the active capture')
    expect('.voice-stop', absent=True)
    untouched()
    click('.voice-add')
    expect(sheet, absent=True)
    draft += '\n\n' + spoken
    untouched()
    click('.chat-form .send')
    expect('.preview-text', spoken)
    expect('.preview-text', file.name)
    ctl('key Escape')
    expect('.desk-dialog', absent=True)
    if panes() != before:
        raise AssertionError('Dictation started or selected an interactive agent')
    deliveries(folder=project)
    events('rpc', 'dictation_start', 'dictation_stop')
    print('PASS: private OMP dictation, disabled, cancel, error, preview replacement, capture identity, '
          'single insertion, original draft and attachment preview, no send')

    # The startup splash and the interactive wizard share a surface role.
    # Neither wizard input nor a delayed /live may reach this pane.
    mode.write_text('setup')
    click('.voice-open')
    expect(sheet, '최근 내용')
    deliveries(folder=project)
    click('.voice-live')
    expect('.choices .flat.chosen', '새 대화')
    expect('.voice-status', '대화 준비 중')
    expect('.voice-setup', absent=True)
    peer, = project.glob('.cataly-offline-omp-*.sock')
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as revisions:
        revisions.sendto(b'scene', str(peer))
        expect('.voice-status', '초기 설정')
        click('.voice-setup')
        expect('.desk-discard', '작성한 내용 버리기')
        ctl('key Escape')
        expect('.desk-discard', absent=True)
        expect('.chat-state', '초기 설정')
        expect(editor, value=draft)
        expect('.attach-chip', file.name)
        events()
        revisions.sendto(b'ready', str(peer))
    expect('.voice-open:not([disabled])')
    events()
    deliveries(0, folder=project)
    print('PASS: setup scene vs splash, '
          'discard cancellation and no delayed call')

    # Reuse that exact agent on a fresh gesture. An active call reports
    # working, which must not disable either mute or end.
    mode.write_text('')
    click('.voice-open')
    click('.voice-live')
    expect('.voice-status', '듣고 있어요')
    expect('.voice-text', '실시간 발화')
    expect('.voice-sheet .desk-description', 'Offline Voice')
    expect('.voice-orb.level-3')
    active = panes()
    deliveries(0, folder=project)
    # Opening a native approval or device picker is an explicit handoff,
    # not a way to discard drafts or tell the user a call ended.
    click('.voice-original')
    expect('.desk-discard', '작성한 내용 버리기')
    ctl('key Escape')
    expect('.desk-discard', absent=True)
    expect('.notice', 'Live 종료 미확인')
    expect(editor, value=draft)
    click('.voice-open:not([disabled])')
    expect('.voice-status', '듣고 있어요')
    click('.voice-mute:not([disabled])')
    expect('.voice-status', '마이크 꺼짐')
    click('.voice-unmute:not([disabled])')
    expect('.voice-status', '듣고 있어요')
    click('.voice-end')
    expect('.voice-status', '닫혔어요')
    dismiss()
    expect(editor, value=draft)
    expect('.attach-chip', file.name)
    events('live', 'mute', 'mute', 'end')

    click('.voice-open:not([disabled])')
    click('.voice-live')
    expect('.voice-status', '듣고 있어요')
    ctl('key Escape')
    expect('.voice-status', '닫혔어요')
    dismiss()
    events('live', 'end')

    # Escape precedes the first card. Keep that card mounted after end so
    # a second Escape really does encounter the same native controls.
    mode.write_text('held')
    click('.voice-open:not([disabled])')
    click('.voice-live')
    expect('.voice-status', '시작 확인 중')
    expect('.chat-state', '응답 중')
    ctl('key Escape')
    expect('.voice-status', '종료 확인 중')
    events('live')
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as revisions:
        revisions.sendto(b'show-live', str(peer))
        expect('.voice-orb.level-1')
        expect('.voice-status', '종료 확인 중')
        expect('.voice-end', absent=True)
        events('end')
        ctl('key Escape')
        expect('.voice-status', '종료 확인 중')
        revisions.sendto(b'close-live', str(peer))
    expect('.voice-status', '닫혔어요')
    dismiss()
    events()
    if panes() != active:
        raise AssertionError('Continuing Live created another pane or changed targets')

    mode.write_text('drop')
    click('.voice-open:not([disabled])')
    click('.voice-live')
    expect('.voice-status', '시작 확인 중')
    ctl('key Escape')
    expect('.voice-status', '원본 확인 필요')
    dismiss()
    expect('.notice', 'Live 종료 미확인')
    click('.voice-open')
    expect('.voice-status', '원본 확인 필요')
    expect('.voice-live', absent=True)
    expect('.voice-dictate', absent=True)
    events('live')
    # A later status read may find an independently started native call.
    # Neither a missed launch nor a deferred Escape may toggle that call.
    mode.write_text('')
    peer, = project.glob('.cataly-offline-omp-*.sock')
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as revisions:
        revisions.sendto(b'external-call', str(peer))
        expect('.chat-state', '응답 중')
        click('.voice-check')
        expect('.voice-status', '듣고 있어요')
        events('live')
        revisions.sendto(b'no-phase', str(peer))
        expect('.voice-status', 'Live 상태 확인 중')
        expect('.voice-mute[disabled]')
        expect('.voice-end:not([disabled])')
        events()
        revisions.sendto(b'replace', str(peer))
    expect('.voice-status', '원본 확인 필요')
    expect('.voice-end', absent=True)
    click('.voice-verified')
    expect(sheet, absent=True)
    expect('.notice', 'Live 종료 미확인', absent=True)
    events()
    deliveries(0, folder=project)
    print('PASS: Live disclosure, fresh and bound chat, busy mute/unmute, stop, Escape before and after card, '
          'lost dispatch without retry, replacement surface and draft safety')


def check_review_and_history(ctl, expect, panes, emit, filename, draft, child_title):
    identity = panes()
    review = '.review'
    inbox = '.desk-attention-result'
    editor = '.chat-form .message'
    target = f'.choices .flat[title="{ATTACH_DRAFT}"]'
    click, enter = controls(ctl, expect)
    expect('.attention-count', absent=True)
    review_file(ctl, expect, filename)

    # The clipped child reply no longer contains this paragraph. Only the
    # original, now hidden, multiline composer should match.
    query = '두 번째 단락'
    click('.workspace-search:not([disabled])')
    enter('.search-query', query)
    expect('.search-draft', query)
    expect('.search-task', absent=True)
    ctl('key Escape')
    expect('.desk-dialog', absent=True)
    pinned_file(expect, filename)
    ctl('key Control+k')
    enter('.search-query', query)
    choose_draft(ctl, expect, query, draft)
    expect(target + '.chosen')
    expect('.outgoing', filename)
    if panes() != identity:
        raise AssertionError('Review search switched the draft to a different conversation')

    review_file(ctl, expect, filename, resume=True)
    # Restore the paragraph while the board is frozen. The subsequent
    # input-wait badge signals that the peer has emitted the revision.
    emit(b'changed')
    emit(b'waiting')
    badge = expect('.attention-count', '1')
    if badge['text'] != '1':
        raise AssertionError(f'Expected one newly waiting conversation: {badge}')
    pinned_file(expect, filename)
    click('.workspace-search:not([disabled])')
    enter('.search-query', query)
    expect('.search-task', (child_title, query))
    expect('.search-draft', query)
    pinned_file(expect, filename)

    # The same key and title can outlive a reply. A stale selection must
    # keep the preview, not silently open different content.
    enter('.search-query', child_title)
    expect('.search-task', child_title)
    expect('.search-draft', absent=True)
    expect('.attention-count', '1')
    emit(b'fresh')
    emit(b'idle')
    expect('.attention-count', absent=True)
    pinned_file(expect, filename)
    click('.search-task')
    expect('.desk-dialog', absent=True)
    expect('.notice', '다시 선택해 주세요.')
    expect('.results-title', absent=True)
    pinned_file(expect, filename)
    ctl('key Control+k')
    enter('.search-query', child_title)
    expect('.search-task', child_title)
    # A state-only change is just as significant as a changed reply.
    emit(b'state:failed')
    emit(b'waiting')
    expect('.attention-count', '1')
    click('.search-task')
    expect('.desk-dialog', absent=True)
    expect('.notice', '다시 선택해 주세요.')
    pinned_file(expect, filename)
    emit(b'state:done')
    emit(b'idle')
    expect('.attention-count', absent=True)
    ctl('key Control+k')
    enter('.search-query', child_title)
    expect('.search-task', child_title)
    click('.search-task')
    expect('.desk-dialog', absent=True)
    expect(review, absent=True)
    expect('.results-title', child_title)
    click(PLAIN_VIEW)
    expect('.results-body .results-plain', '보드에서 읽는 하위 결과.')
    expect('.results-body .results-plain', query, absent=True)
    if panes() != identity:
        raise AssertionError('Review search jumped to the original terminal instead of task details')

    review_file(ctl, expect, filename, resume=True)
    emit(b'waiting')
    expect('.attention-count', '1')
    pinned_file(expect, filename)
    ctl('click .attention-open')
    expect('.inbox-leave-review', '파일 검토를 나가고 새로고침')
    expect(inbox, absent=True)
    pinned_file(expect, filename)
    if panes() != identity:
        raise AssertionError('An arriving attention notice changed the focused pane')

    ctl('click .inbox-leave-review')
    expect(review, absent=True)
    expect('.inbox-leave-review', absent=True)
    expect('.results-title', absent=True)
    row = expect(inbox, ATTACH_DRAFT)
    if '확인 필요' not in row['text'] or ctl('tree .halo ' + inbox)['count'] != 1:
        raise AssertionError(f'Inbox did not refresh to the one waiting conversation: {row}')
    if panes() != identity:
        raise AssertionError('Refreshing the inbox jumped to the original pane')
    ctl('click ' + inbox)
    expect('.results-title', ATTACH_DRAFT)
    expect(PLAIN_VIEW, '텍스트 보기')
    ctl('click ' + PLAIN_VIEW)
    expect('.results-body .results-plain', 'turn 1: complete.')
    expect('.results-body .results-plain', '하위 결과', absent=True)
    expect('.results-context button', '원본에서 확인')
    if panes() != identity:
        raise AssertionError('Opening the inbox result jumped to the original terminal')

    # Load the retained burst before asking the peer to become idle; the
    # resulting attention clear is observed after the TSP frames are emitted.
    emit(b'partial')
    emit(b'history')
    emit(b'idle')
    expect('.attention-count', absent=True)
    expect('.results-title', ATTACH_DRAFT)
    ctl('click .compact-nav button:nth-child(2)')
    expect(editor, value=draft)
    # Reselect through another already open chat to take a fresh transcript
    # snapshot. History insertion intentionally leaves the last reply intact.
    expect(target + '.chosen')
    other = '.choices .flat:not(.chosen):not([disabled])'
    expect(other)
    ctl('click ' + other)
    expect(target + ':not(.chosen)')
    ctl('click ' + quoted(target))
    expect(target + '.chosen')
    expect('.older-messages:not([disabled])', '이전 메시지 불러오기')
    expect('.outgoing', '이전 요청 07')
    expect('.outgoing', '이전 요청 01', absent=True)
    ctl('click .older-messages')
    expect('.outgoing', '이전 요청 01')
    expect('.answer .prose', '이전 응답 01')
    expect('.outgoing', filename)
    expect('.answer .prose', 'turn 1: complete.')
    expect('.older-messages', absent=True)
    expect(editor, value=draft)
    if panes() != identity:
        raise AssertionError('Loading older messages changed the conversation pane')


def check_live_board(ctl, expect, panes, emit, child_title):
    identity = panes()
    board = '.live-board > .board'
    inspector = '.live-board > .live-inspector'
    title = '.inspector-title'
    reply = '.inspector-reply'
    sheet = '.sheet[title="maple"]'
    cues = '.caption:is(.cue-a,.cue-b)'
    fresh = '보드에서 읽는 하위 결과.'
    revised = '같은 상태에서 바뀐 관측 응답.'

    def click(selector):
        expect(selector)
        ctl('click ' + quoted(selector))

    def pinned(text=child_title):
        expect(board + ' .map')
        expect(inspector)
        expect(title, text)
        expect('.caption.selected .caption-title', text)
        expect('.results-title', absent=True)

    def unpinned():
        expect(board + ' .map')
        expect(inspector, absent=True)
        expect('.results-title', absent=True)

    def cue(state):
        classes = expect(cues + '.cue-' + state, child_title)['class'].split()
        pulse, = {'cue-a', 'cue-b'}.intersection(classes)
        return pulse

    def no_cue():
        expect(cues, child_title, absent=True)

    def center(node):
        x, y, w, h = node['rect']
        return x + w / 2, y + h / 2

    ctl('size 1100 760 1')
    ctl('reduce-motion on')
    emit(b'fresh')
    ctl('key Control+3')
    unpinned()
    ctl('key 0')
    fit = expect('.board-tools .zoom')['text']
    click('.board-tools button[title="축소"]')
    if expect('.board-tools .zoom')['text'] == fit:
        raise AssertionError('The board zoom control did not change the camera')
    ctl('key 0')
    expect('.board-tools .zoom', fit)

    # Click through the caption to the real native map hit region.
    x, y = center(expect('.caption', child_title))
    ctl(f'click {x:.2f} {y:.2f}')
    pinned()
    expect(sheet + ':is(.chosen,.selected)')
    expect(reply, fresh)
    expect('.inspector-events', 'docs/fixture.md')
    expect('.inspector-events', 'bash')
    expect('.inspector-events', 'FIXTURE_PRIVATE_COMMAND', absent=True)
    expect(inspector + ' textarea:not([readonly])', absent=True)
    no_cue()

    ctl('key ArrowUp')
    expect(title, child_title, absent=True)
    pinned(expect('.caption.selected .caption-title')['text'])
    ctl('key ArrowDown')
    pinned()
    ctl('a11y focus .inspector-scroll')
    if not expect('.inspector-scroll').get('focused'):
        raise AssertionError('The inspector scroll region could not be focused')
    ctl('key ArrowUp')
    pinned()
    ctl('key Escape')
    unpinned()

    # Tern's native copy receipt from the preceding scenario can still cover
    # the bottom row. Wait for it to clear before aiming at an actual button.
    deadline = time.monotonic() + 6
    while ctl('tree .toast.receipt')['count']:
        if time.monotonic() >= deadline:
            raise AssertionError('A clipboard receipt still covers the board controls')
        time.sleep(.05)
    click(sheet)
    pinned()
    ctl('key f')
    unpinned()
    expect('.board-cap .on', '활동 따라가는 중')
    click(f'.recent[title="{child_title}"]')
    pinned()

    # Modal Escape and IME input belong to search, not to the board behind it.
    ctl('key Control+k')
    expect('.desk-dialog', '검색')
    ctl('preedit "가"')
    ctl('commit "가"')
    expect('.search-query', value='가')
    ctl('key Escape')
    expect('.desk-dialog', absent=True)
    pinned()

    emit(b'state:working')
    working = cue('working')
    for _ in range(2):
        emit(b'repeat')
        click('.desktop-refresh')
        if cue('working') != working:
            raise AssertionError('An unchanged child state replayed its cue')
    emit(b'evidence')
    expect(reply, revised)
    expect('.inspector-events', 'docs/revised-fixture.md')
    expect('.inspector-events', 'docs/fixture.md', absent=True)
    if cue('working') != working:
        raise AssertionError('Changed reply or tool evidence replayed a state cue')
    emit(b'state:waiting')
    if cue('waiting') == working:
        raise AssertionError('A fresh state edge did not receive a new cue')
    emit(b'state:done')
    cue('done')
    pinned()

    emit(b'partial')
    expect(inspector, '일부 기록')
    no_cue()
    emit(b'state:failed')
    expect('.caption.selected .status.failed', '오류')
    no_cue()
    emit(b'fresh')
    expect(reply, fresh)
    expect(inspector, '일부 기록', absent=True)
    no_cue()
    emit(b'state:done')
    cue('done')

    # A drag must move the card, not navigate or replace the pin. Returning from
    # explicit details restores that layout and doesn't cue an off-board edge.
    card = '.caption.selected'
    x, y = center(expect(card, child_title))
    ctl('a11y scroll-into-view ' + card)
    if center(expect(card, child_title)) != (x, y):
        raise AssertionError('Scrolling to a visible card shifted the board underneath it')
    ctl(f'down {x:.2f} {y:.2f}')
    ctl(f'move {x + 36:.2f} {y + 24:.2f}')
    ctl(f'up {x + 36:.2f} {y + 24:.2f}')
    pinned()
    moved_card = expect(card, child_title)
    moved = center(moved_card)
    if moved[0] < x + 18:
        raise AssertionError(f'Dragging the canvas card did not move it: {(x, y)} -> {moved}')
    zoom = expect('.board-tools .zoom')['text']
    board_before, map_before = (expect(selector)['rect'] for selector in (board, board + ' .map'))
    click('.inspector-details:not([disabled])')
    expect('.results-title', child_title)
    expect(board, absent=True)
    emit(b'state:working')
    expect('.results-hero .status.working', '진행 중')
    ctl('key Escape')
    pinned()
    expect(reply, fresh)
    expect('.board-tools .zoom', zoom)
    returned_card = expect(card, child_title)
    if any(abs(a - b) > 2 for a, b in zip(moved, center(returned_card))):
        board_after, map_after = (expect(selector)['rect'] for selector in (board, board + ' .map'))
        raise AssertionError(
            f'Returning from full results lost the canvas card position: '
            f'card {moved_card["rect"]} -> {returned_card["rect"]}; '
            f'board {board_before} -> {board_after}; map {map_before} -> {map_after}; '
            f'zoom {zoom}, viewport {ctl("state")["viewport"]}')
    no_cue()

    # Bounded tool history isn't a gap in the observed child state.
    emit(b'many-tools')
    expect('.inspector-events', 'docs/fixture-tool-5.md')
    if ctl('tree .halo .inspector-events > li')['count'] != 6:
        raise AssertionError('The inspector did not bound the tool history to six observed events')
    expect(reply, fresh)
    expect(inspector, '일부 기록')
    no_cue()
    emit(b'state:waiting')
    waiting = cue('waiting')
    emit(b'state:done')
    if cue('done') == waiting:
        raise AssertionError('A fresh settled-state edge did not receive a new cue')
    expect('.inspector-meta .status', '일부 기록')
    expect(inspector, '새 결과', absent=True)

    ctl('size 720 550 1')
    pinned()
    emit(b'replace')
    expect('.caption .caption-title', '교체된 원본 대화')
    expect('.caption .caption-title', child_title)
    expect('.inspector-missing')
    expect(reply, absent=True)
    expect(inspector + ' button:not(.inspector-close)', absent=True)
    expect('.caption.selected .caption-title', child_title, absent=True)
    no_cue()

    # The same task label is selectable only by a new user gesture.
    ctl('a11y scroll-into-view ' + quoted(sheet))
    click(sheet)
    pinned()
    expect(reply, '교체된 원본의 하위 결과.')
    emit(b'remove')
    expect(sheet, absent=True)
    expect('.inspector-missing')
    expect(reply, absent=True)
    expect(inspector + ' button:not(.inspector-close)', absent=True)

    ctl('a11y focus .inspector-close')
    if not expect('.inspector-close').get('focused'):
        raise AssertionError('The unavailable inspector close button could not be focused')
    ctl('key Enter')
    unpinned()
    if panes() != identity:
        raise AssertionError('Using the board inspector changed the native panes or focused project')

    # Pin the parent before changing its history so a generic title cannot
    # accidentally select a different task after the projection is clipped.
    ctl('size 1100 760 1')
    parent = '.sheet[title="교체된 원본 대화"]'
    ctl('a11y scroll-into-view ' + quoted(parent))
    click(parent)
    pinned('교체된 원본 대화')
    emit(b'parent-tools')
    if expect(reply, '원본 응답 표식')['text'] != '원본 응답 표식':
        raise AssertionError('The board exposed a hidden or thinking block as a reply')
    targets = ctl('tree .halo .inspector-events .inspector-target')['nodes']
    if [target['text'] for target in targets] != [f'docs/parent-{i}.md' for i in range(6, 0, -1)]:
        raise AssertionError(f'Expected the latest six parent tools, newest first: {targets}')
    emit(b'stale-prefix')
    fallback = '대화가 길어 최근 내용을 읽지 못함'
    old_prompt, old_answer = '오래된 요청 표식', '오래된 응답 표식'
    pinned(fallback)
    expect('.inspector-observation', '일부 기록')
    expect(board + ' .caption-title', old_prompt, absent=True)
    expect(title, old_prompt, absent=True)
    expect(reply, old_answer, absent=True)
    expect('.inspector-badge', absent=True)

    click('.inspector-details:not([disabled])')
    expect('.results-title', fallback)
    expect('.results-notice', '일부 기록')
    expect('.results-request .results-plain', old_prompt, absent=True)
    expect('.results-body .results-plain', old_answer, absent=True)
    expect('.results-mark', absent=True)
    expect('.results-badge', '새 결과', absent=True)
    # No response toolbar means there's no slice to open and quote.
    expect('.results-toolbar', absent=True)
    ctl('size 720 600 1')
    click('.compact-nav button:nth-child(1)')
    expect('.home')
    expect('.results-recap-row', fallback, absent=True)
    expect('.results-recap-row', old_prompt, absent=True)
    if panes() != identity:
        raise AssertionError('Reviewing a truncated observation changed the native panes or focused project')


def check_late_idle(project, ctl, expect, deliveries, draft):
    editor = '.chat-form .message'
    prompt, answer = 'late-at-idle', 'Cataly-Offline turn 4: complete.'
    expect('.model-name:not([disabled])', 'Cataly-Offline')
    expect(editor, value='')
    ctl('click ' + editor)
    ctl('commit ' + quoted(prompt))
    expect(editor, value=prompt)
    ctl('key Control+Enter')
    expect('.chat-state', '전달 여부 미확인')
    expect('.unconfirmed', prompt)
    expect(editor, value='')
    ctl('click ' + editor)
    ctl('commit ' + quoted(draft))
    expect(editor, value=draft)
    expect('.unconfirmed', prompt)

    # The fixture binds this socket only after it receives the prompt. Keep
    # the echo withheld until the next draft is visibly independent of it.
    deadline = time.monotonic() + 6
    while not (sockets := [p for p in project.glob('.cataly-offline-omp-*.sock') if p.is_socket()]):
        if time.monotonic() >= deadline:
            raise AssertionError('The peer did not receive the late-at-idle prompt')
        time.sleep(.05)
    peer, = sockets
    deliveries(2, 4)
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as revisions:
        revisions.sendto(b'late-at-idle', str(peer))

    def settled():
        expect('.answer .prose', answer)
        expect('.chat-form .send:not([disabled])')
        expect(editor, value=draft)
        expect('.unconfirmed', absent=True)
        expect('.chat-page .notice', '전달 여부', absent=True)
        for selector, text in (('.outgoing', prompt), ('.answer .prose', answer)):
            nodes = ctl('tree .halo ' + selector)['nodes']
            matches = [node.get('text', '') for node in nodes if text in node.get('text', '')]
            if matches != [text]:
                raise AssertionError(f'Expected one settled {selector} for {prompt!r}: {matches}')
        deliveries(2, 4)

    settled()
    ctl('key Escape')
    expect('.home .task-row')
    ctl('click .compact-nav button:nth-child(2)')
    settled()


def exercise(scratch, mode=''):
    project = scratch / ('가 프로젝트' if mode in ('--control', '--scale') else 'project')
    control = scratch / 'control.sock'
    profile = scratch / 'profile'
    env = {k: os.environ[k] for k in ('DISPLAY', 'XAUTHORITY') if k in os.environ}
    home = scratch / 'home'
    env.update(HOME=str(home), XDG_RUNTIME_DIR=str(scratch / 'runtime'),
               XDG_CONFIG_HOME=str(home / '.config'), XDG_DATA_HOME=str(home / '.local/share'),
               XDG_STATE_HOME=str(home / '.local/state'), XDG_CACHE_HOME=str(home / '.cache'),
               TMPDIR=str(scratch / 'tmp'), SHELL=str(scratch / 'sh'),
               DBUS_SESSION_BUS_ADDRESS=f'unix:path={scratch}/no-bus',
               LANG='C.UTF-8', PATH=f'{scratch}:/usr/bin:/bin', STENCIL_GPU='cpu',
               TERN_AUTH_URL='http://127.0.0.1:1', TERN_BUILD_URL='http://127.0.0.1:1',
               CATALY_PROFILE=str(profile))
    app = scratch / 'cataly'

    def ctl(line, *, rejected=None):
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(5)
            sock.connect(str(control))
            sock.sendall((line + '\n').encode())
            result = json.loads(sock.makefile('rb').readline())
        if rejected is not None:
            if result.get('ok') is not False or not result.get('error', '').startswith(rejected):
                raise AssertionError(f'Expected {line!r} to be rejected with {rejected!r}: {result}')
        elif not result.get('ok'):
            raise RuntimeError(f'{line}: {result}')
        return result

    def expect(selector, text='', timeout=6, *, absent=False, value=None, value_parts=()):
        parts = (text,) if isinstance(text, str) else text
        deadline = time.monotonic() + timeout
        nodes = []
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise RuntimeError('Cataly closed unexpectedly')
            if control.is_socket():
                nodes = ctl('tree .halo ' + selector)['nodes']
                matches = [node for node in nodes if all(part in node.get('text', '') for part in parts)
                           and (value is None or node.get('value') == value)
                           and all(part in node.get('value', '') for part in value_parts)]
                if absent and not matches:
                    return
                if not absent and matches:
                    return matches[0]
            time.sleep(.05)
        if absent:
            raise AssertionError(f'Still visible {selector} {text}: {nodes}')
        raise AssertionError(f'Missing {selector} {text} (value={value!r}, parts={value_parts!r}): {nodes}')

    def panes():
        state = ctl('state')
        return [t['panes'] for t in state['tabs']], state['focused']['id']

    def deliveries(*turns, config=(), folder=project):
        counts = [p.read_text().splitlines() for p in folder.glob('.cataly-offline-omp-*.count')]
        expected = [['invocation'] + ['read'] * n for n in turns]
        if config:
            expected[-1].extend(config)
        if sorted(counts) != sorted(expected):
            raise AssertionError(f'Expected deliveries {expected} in {folder}: {counts}')

    # The window registers CSS extensions that Tern's standalone catalog may
    # reject. Validate the cold catalog too, before a daemon can answer.
    catalog = json.loads(subprocess.check_output(
        [app, 'plugin', 'list', '--json'], cwd=scratch, env=env, timeout=6))
    if catalog['problems'] or not any(p['id'] == 'cataly' and p['status'] == 'ready' and p['window']
                                     for p in catalog['plugins']):
        raise AssertionError(f'Cataly did not load in the Tern catalog: {catalog["problems"]}')
    print('PASS: cold Tern plugin catalog')

    # Also bind the native New agent block path (settings/Live) to the
    # isolated peer. Its absolute command must match the staged chat module.
    settings = profile / 'settings.json'
    config = json.loads(settings.read_text())
    config.update(agent_command=str(scratch / 'omp'), agent_placement='new_tab')
    settings.write_text(json.dumps(config))
    started = time.monotonic()
    process = subprocess.Popen([app, '--control', control, project], cwd=scratch, env=env)

    def checkpoint(name):
        rss = ''
        status = Path(f'/proc/{process.pid}/status')
        if sys.platform == 'linux' and status.is_file():
            with status.open() as fields:
                rss = next((f' rss_kib={line.split()[1]}' for line in fields if line.startswith('VmRSS:')), '')
        print(f'SCALE {name} window={process.pid} elapsed_s={time.monotonic() - started:.3f}{rss}', flush=True)

    def reconnect():
        nonlocal control, process
        ctl('quit')
        if process.wait(timeout=5) != 0:
            raise AssertionError('First window did not exit cleanly')
        # No directory argument: reattach to the existing layout, not a new project.
        control = scratch / 'restored.sock'
        process = subprocess.Popen([app, '--control', control], cwd=scratch, env=env, stdin=subprocess.DEVNULL)
        expect('.home', timeout=12)

    try:
        expect('.empty .primary', timeout=12)
        if mode == '--scale':
            check_scale(project, env, ctl, expect, *controls(ctl, expect), checkpoint, reconnect)
            return
        before = panes()
        ctl('click .empty .primary')
        if not expect('.compose .message').get('focused'):
            raise AssertionError('Typing would not reach the Cataly composer')
        if mode == '--control':
            ControlCases(project, ctl, expect, *controls(ctl, expect)).run()
            if sys.platform == 'linux':
                check_allocator_environment(scratch, process.pid)
                print('PASS: no mimalloc environment in window, daemon, login or pane shells, or held offline OMP')
            return
        if mode == '--voice':
            ctl('size 720 600 1')
            check_voice(project, ctl, expect, panes, deliveries, *controls(ctl, expect))
            return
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

        draft = '설정을 열어도 남는 초안'
        check_late_idle(project, ctl, expect, deliveries, draft)

        # Highlighting and dismissing a confirmation must not commit a model
        # or send the draft to the fixture's provider path.
        expect('.model-name:not([disabled])', 'Cataly-Offline')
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
        deliveries(2, 4, config=('models-open', 'models-select', 'models-activate',
                                 'agents-open', 'agents-toggle', 'agents-close'))
        print('PASS: draft only, Escape, multiline, single start, streaming, follow-up, interrupt, '
              'reselect, 4 KiB, compact layout, late receipt with idle, idle without echo, model and agent pickers')
        check_desktop(scratch, ctl, expect, panes, deliveries)
        deliveries(2, 4, config=('models-open', 'models-select', 'models-activate',
                                 'agents-open', 'agents-toggle', 'agents-close'))
        print('PASS: compact project identity, independent drafts, attachments and native drop, '
              'settings, message and draft search, child recap and revisions, clipboard and unsent feedback, '
              'pinned review search, project switching, explicit inbox exit and older conversation history')
        print('PASS: live board map, sheet and sidebar pins, keyboard and IME, '
              'fresh state cues, changed and partial evidence, bounded tools and stale turn suppression, '
              'camera return, source replacement and task removal')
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
    bundled = sys.argv[1:2] == ['--bundled']
    args = sys.argv[2:] if bundled else sys.argv[1:]
    if (not args or args[0].startswith('--') or args[1:] not in ([], ['--voice'], ['--control'], ['--scale'])
            or not os.environ.get('DISPLAY')):
        sys.exit(__doc__)
    mode = args[1] if len(args) == 2 else ''
    with tempfile.TemporaryDirectory(prefix='cataly-chat-', dir='/tmp') as folder:
        scratch = Path(folder)
        stage(Path(args[0]).resolve(), scratch, control_only=mode == '--control', bundled=bundled, scale=mode == '--scale')
        if mode in ('--control', '--scale'):
            sys.dont_write_bytecode = True
            sys.path.insert(0, str(HERE))  # python3 -I omits the script's own directory.
        if mode == '--control':
            from control_cases import ControlCases, stage_control
            stage_control(scratch)
        elif mode == '--scale':
            from control_session import isolate_speech
            from scale_cases import check_scale
            isolate_speech(scratch)
            (scratch / '.scale').touch()
        exercise(scratch, mode)
