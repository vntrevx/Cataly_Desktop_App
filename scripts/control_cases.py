#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = []
# ///

# ─── How to run ───
# CATALY_CAPTURE_DIR=/tmp/cataly-shots xvfb-run -a python3 -I scripts/check-tern-chat.py target/Cataly --control
# ──────────────────

"""Native control regressions. Only private staged executables see test inputs."""

from __future__ import annotations

from pathlib import Path
import shutil
import time
from typing import Final, cast

from control_session import EDITOR, RECORD, ControlSession, Element, Node, effects, emit, isolate_speech

FIRST: Final = '빌드 점검'
AFTER: Final = '받아쓴 문장 @검토'
DRAFT: Final = '예약을 바꿔도 남는 초안'
SWITCH: Final = '프로젝트전환'
OTHER: Final = 'PRIVATE_PROMPT'
LOST: Final = '결과 미도착'
PICKER_TURN: Final = '일정점검'


class TitleBox(Node):
    rect: list[float]


class TitleStyle(Element):
    visible: bool
    opacity: str


def stage_control(scratch: Path) -> None:
    """Opt into the controllable peer and intercept speech at the executable boundary."""
    peer = scratch / 'omp'
    peer.rename(scratch / 'offline_fixture.py')
    shutil.copy(Path(__file__).parent / 'fixtures/control_peer.py', peer)
    peer.chmod(0o700)
    isolate_speech(scratch)


class ControlCases(ControlSession):
    def preview_during_steer(self) -> None:
        draft = '검토 @문서'
        self.enter(EDITOR, draft)
        self.click('.live-after:not([disabled])')
        self.expect('.preview-text', '=> ' + draft)
        self.expect('.preview-send:not([disabled])')
        self.shot('preview-pending')
        # Working throughout, but the preview was for the preceding turn.
        emit(self.project, b'consume')
        self.expect(RECORD, ('지금 전달', FIRST, '기록 확인'))
        self.expect('.preview-send:not([disabled])', absent=True)
        if self.ctl('tree .halo .preview-send')['nodes']:
            self.ctl('key Escape')
        self.expect(EDITOR, value=draft)
        self.shot('preview-invalidated')
        self.click(EDITOR)
        self.ctl('key Meta+a')
        self.ctl('key Backspace')
        self.expect(EDITOR, value='')

    def approval_during_followup(self) -> None:
        def pending() -> None:
            self.expect('.live-withdraw:not([disabled])')
            self.expect(RECORD, (AFTER, 'OMP 대기'))
            self.expect('.chat-page .notice', '전달 여부', absent=True)
            self.expect('.attention-count', absent=True)

        pending()
        emit(self.project, b'approval')
        self.expect('.chat-state', '승인')
        self.expect('.live-withdraw:not([disabled])', absent=True)
        self.expect('.attention-count', '1')
        self.click('.attention-open')
        self.expect('.desk-attention-result .desk-tag', '승인 대기')
        self.shot('approval-pending')
        self.click('.desk-close')
        emit(self.project, b'answered')
        pending()
        self.expect(EDITOR, value=DRAFT)

    def picker_during_steer(self) -> None:
        self.enter(EDITOR, PICKER_TURN)
        self.click('.live-steer:not([disabled])')
        self.expect(RECORD, (PICKER_TURN, 'OMP 대기'))
        self.enter(EDITOR, DRAFT)
        self.click('.model-name:not([disabled])')
        self.expect('.picker-row.picker-current', 'Cataly-Offline')
        emit(self.project, b'consume')
        # The board sees the new prompt even while the picker owns the layer.
        self.expect(f'.choices .flat[title="{PICKER_TURN}"]')
        self.shot('picker-consumed')
        self.click('.picker-close')
        self.expect('.picker-sheet', absent=True)
        self.expect(RECORD, (PICKER_TURN, '기록 확인'))
        self.expect('.live-steer:not([disabled])')
        self.expect(EDITOR, value=DRAFT)

    def native_motion(self) -> None:
        # The peer holds the first reply until explicitly advanced. Check the
        # same working tab and both carets, not unrelated motion in Cataly.
        targets = (
            '#tabbar .tt.on.working .nm',
            '#tabbar .tt.on.working .tn-face[data-st="working"]',
            '#panel .sf-editor.focused .sf-caret',
            '#panel .sf-md .md.streaming > p:last-child',
        )
        query = 'dump ' + ', '.join(targets)

        def expect_motion(*, playing: bool) -> None:
            deadline = time.monotonic() + 6
            while True:
                # dump and stats share element paths. The streaming caret is
                # the generated ::after child of the reply's final paragraph.
                paths = [node['path'] for node in self.ctl(query)['elements']]
                running = self.ctl('stats')['animating']['elements']
                if len(paths) == len(targets) and all(
                    any(item == path or item.startswith(path + '>') for item in running) == playing
                    for path in paths
                ):
                    return
                if time.monotonic() >= deadline:
                    raise AssertionError(f'Expected native motion playing={playing}: {paths=}, {running=}')
                time.sleep(.05)

        self.expect(EDITOR, value='')
        self.ctl('reduce-motion off')
        try:
            expect_motion(playing=False)
            self.ctl('plugins run plugin.cataly.show')
            self.expect('.navigation', absent=True)
            # Dismissal can restore focus to the original shell tab.
            if not self.ctl('tree #tabbar .tt.on.working')['nodes']:
                self.ctl('tab next')
            expect_motion(playing=True)
            self.ctl('plugins run plugin.cataly.show')
            self.click('.navigation button[title="대화"]')
            self.expect(RECORD, (FIRST, '기록 확인'))
            self.expect('.chat-form .stop')
            self.expect(EDITOR, value='')
            expect_motion(playing=False)
        finally:
            self.ctl('reduce-motion on')

    def delivery(self) -> None:
        self.start(FIRST)
        self.native_motion()
        self.enter(EDITOR, FIRST)
        self.ctl('key Control+Enter')
        self.expect(EDITOR, value=FIRST)
        self.expect('.live-steer:not([disabled])')
        self.shot('active')
        self.ctl('size 720 600 1')
        self.shot('compact')
        self.click('.live-steer:not([disabled])')
        self.expect(RECORD, ('지금 전달', FIRST, 'OMP 대기'))
        self.expect(EDITOR, value='')
        self.shot('queued')
        # An identical earlier prompt must not count as this receipt.
        self.preview_during_steer()
        seen = self.ctl('tree .halo .outgoing:not(.unconfirmed)')['nodes']
        if [row['text'] for row in seen] != [FIRST, FIRST]:
            raise AssertionError(f'Expected two independent, settled prompts: {seen}')
        self.shot('observed')
        # The existing private RPC peer supplies a final transcription; the
        # busy agent must not receive /live or an implicit instruction.
        self.click('.voice-open:not([disabled])')
        self.expect('.voice-dictate')
        self.expect('.voice-live', absent=True)
        self.click('.voice-dictate')
        self.expect('.voice-orb.level-4')
        self.click('.voice-stop')
        self.expect('.voice-text', AFTER)
        self.shot('dictation')
        self.click('.voice-add')
        self.expect(EDITOR, value=AFTER)
        self.click('.live-after:not([disabled])')
        self.expect('.preview-text', '=> ' + AFTER)
        self.shot('preview')
        effects(self.project, ('send', FIRST), ('send', FIRST))
        self.click('.preview-send:not([disabled])')
        self.expect(RECORD, ('다음에 전달', AFTER, 'OMP 대기'))
        self.enter(EDITOR, DRAFT)
        self.shot('after')
        self.approval_during_followup()
        self.click('.live-withdraw:not([disabled])')
        self.expect(RECORD, (AFTER, '원본 초안'))
        self.expect(EDITOR, value=DRAFT)
        self.expect('.live-steer:not([disabled])', absent=True)
        self.shot('restored')
        emit(self.project, b'clear')
        self.ctl('size 1080 740 1')
        self.expect('.live-steer:not([disabled])')

    def reserve(self, model: str, effort: str, scenario: str) -> None:
        self.click('.model-name:not([disabled])')
        self.expect('.picker-row:not(.picker-current)', model)
        self.click('.picker-row:not(.picker-current)')
        self.expect('.picker-row.picker-selected', model)
        self.click('.picker-steps-choice:not(.picker-on):not([aria-disabled])')
        self.expect('.picker-steps-choice.picker-on', effort)
        self.click('.picker-action.picker-primary:not([aria-disabled])')
        self.expect('.picker-confirm', (model, effort, '비용'))
        self.shot('model-' + scenario)
        self.click('.picker-apply')
        self.expect('.picker-sheet', absent=True)
        self.expect('.model-reservation', (model, effort, '예약'))
        self.expect('.model-cancel:not([disabled])')

    def models(self) -> None:
        self.reserve('Cataly-Oak', '높음', 'cancel')
        self.expect('.model-name', 'Cataly-Offline')
        self.shot('reserved')
        self.click('.model-cancel')
        self.expect('.model-cancel', absent=True)
        emit(self.project, b'finish')
        self.expect('.chat-form .send:not([disabled])')
        self.expect(EDITOR, value=DRAFT)
        self.expect('.model-name', ('Cataly-Offline', '낮음'))
        self.shot('canceled')
        self.start(DRAFT)
        self.reserve('Cataly-Oak', '높음', 'apply')
        self.expect('.model-name', 'Cataly-Offline')
        emit(self.project, b'finish')
        self.expect('.model-name:not([disabled])', ('Cataly-Oak', '높음'))
        self.expect('.model-reservation', '적용 확인')
        self.expect('.model-cancel', absent=True)
        self.shot('applied')

    def switch_and_recheck(self, second: Path) -> None:
        self.start(SWITCH)
        self.reserve('Cataly-Offline', '낮음', 'switch')
        self.click('.project-open')
        self.enter('.project-path', str(second))
        self.click('.project-apply')
        self.expect('.chat-project-path', str(second))
        self.expect('.model-cancel', absent=True)
        emit(self.project, b'finish')
        self.start(OTHER)
        self.ctl('key Escape')
        brief = self.expect('.briefing.idle .brief-text', (self.project.name, second.name, '진행 중 1건'))['text']
        if any(private in brief for private in ('/', SWITCH, OTHER, 'Cataly-Oak', 'turn ')):
            raise AssertionError(f'Briefing exposed private session data: {brief}')
        self.expect('.brief-start')
        self.expect('.brief-stop', absent=True)
        self.shot('home')
        self.ctl('size 720 600 1')
        self.shot('compact-home')
        self.click('.compact-nav button[title="대화"]')
        self.enter(EDITOR, LOST)
        self.click('.live-steer:not([disabled])')
        self.expect(RECORD, (LOST, 'OMP 대기'))
        self.enter(EDITOR, DRAFT)
        emit(second, b'lose')
        self.expect(RECORD, (LOST, '미확인'))
        self.click('.chat-recheck')
        self.expect(RECORD, (LOST, '미확인'))
        self.expect(EDITOR, value=DRAFT)
        self.expect('.live-withdraw', absent=True)
        self.shot('lost')
        self.ctl('size 1080 740 1')
        self.click(f'.choices .flat[title="{SWITCH}"]')
        self.expect('.model-name:not([disabled])', ('Cataly-Oak', '높음'))

    def requests(self) -> None:
        tag = '.desk-attention-result .desk-tag'
        emit(self.project, b'approval')
        self.expect('.chat-state', '승인')
        self.click('.attention-open')
        self.expect(tag, '승인 대기')
        self.shot('approval')
        emit(self.project, b'question')
        self.click('.inbox-refresh')
        self.expect(tag, '질문 대기')
        self.expect(tag, '승인 대기', absent=True)
        self.shot('question')
        self.click('.desk-close')
        emit(self.project, b'answered')
        self.expect('.model-name:not([disabled])')

    def check_states(self) -> None:
        # Inspect both views of the same snapshot. Only the peer advances the
        # tool and dismisses the dialog; no input goes to the approval surface.
        def observe(event: bytes, proof: str, state: str) -> None:
            def check(summary: str, row: str, header: str, actions: str) -> None:
                label = self.expect(summary, proof)['text']
                self.expect(row + ' .status', state)
                if event in (b'check-dialog', b'bash-dialog'):
                    self.expect(header + ' .status', '승인 대기')
                if event == b'check-ask':
                    guarded = ' button[aria-keyshortcuts="Space"]:not([disabled]):not([aria-disabled])'
                    self.expect(actions + guarded, '원본에서 확인')
                    self.expect(actions + ' .results-note', 'Space 키')
                text = self.expect(row)['text']
                forbidden = ('PRIVATE_ARGUMENT', 'Tool call denied', '진행 중', '실행 중', '명령 성공')
                if event == b'nonzero':
                    self.expect(row, '종료 코드 1')
                    forbidden += ('거절',)
                else:
                    forbidden += ('종료 코드', '명령 실패', '오류')
                if any(term in label or term in text for term in forbidden):
                    raise AssertionError(f'Unexpected tool claims for {event}: {label}, {text}')

            emit(self.project, event)
            self.click('.desktop-refresh')
            if event == b'bash-dialog':
                self.expect('.results-title', '테스트 명령 승인 검토')
            elif event == b'write-long':
                self.expect('.results-request .results-plain', '작성 전 승인 필요')
                self.expect('.results-title', '작성 전 승인 필요', absent=True)
            check('.proof-summary', '.results-step', '.results-topline', '.results-context')
            self.expect('.results-context', '관측된 도구 사용', absent=True)
            self.shot('results-' + event.decode())
            self.ctl('key Escape')
            check('.inspector-proof', '.inspector-event', '.inspector-meta', '.inspector-actions')
            self.shot('inspector-' + event.decode())
            self.click('.inspector-details:not([disabled])')
            self.expect('.proof-summary', proof)

        observe(b'check-ask', '검사 승인 대기', '승인 대기')
        observe(b'check-denied', '검사 승인 거절', '승인 거절')
        observe(b'check-dialog', '검사 결과 미확인', '확인 필요')
        observe(b'bash-dialog', '검사 결과 미확인', '확인 필요')
        observe(b'stock-bash', '검사 거절 보고', '거절 보고')
        observe(b'stock-write', '검사 근거 없음', '거절 보고')
        observe(b'write-long', '검사 결과 미확인', '거절 보고')
        observe(b'nonzero', '검사 명령 실패', '오류')

    def result_title(self) -> None:
        # Measure a real one-line heading at each breakpoint, not the font
        # size or a hard-coded line-height. Native line boxes round to pixels.
        def box(selector: str, text: str) -> list[float]:
            return cast(TitleBox, self.expect(selector, text))['rect']

        sizes = ((720, 600), (1080, 740))
        lines: dict[int, float] = {}
        for width, height in sizes:
            self.ctl(f'size {width} {height} 1')
            lines[width] = box('.results-title', '새 요청')[3]

        emit(self.project, b'headline')
        self.click('.desktop-refresh')
        title = self.expect('.results-request .results-plain', ('ReleaseCandidate', '보고서로 정리해 주세요'))['text']
        selector = f'.results-hero h1.results-title[aria-label="{title}"][title="{title}"]'
        for width, height in sizes:
            self.ctl(f'size {width} {height} 1')
            x, y, w, h = box(selector, title)
            element, = self.ctl('dump .halo .results-hero .results-title')['elements']
            style = cast(TitleStyle, element)
            if not style['visible'] or float(style['opacity']) <= 0:
                raise AssertionError(f'Hidden result heading at {width}: {style}')
            if not (0 <= x < x + w <= width and 0 <= y < y + h <= height
                    and lines[width] - 1 <= h <= 2 * lines[width] + 1):
                raise AssertionError(f'Heading outside viewport or line budget: {width=} {x=} {y=} {w=} {h=} {lines=}')
            self.shot(f'result-title-{width}')

    def proof(self) -> None:
        self.ctl('key Control+3')
        self.expect('.live-board .map')
        self.ctl('key 0')
        zoom = '.board-tools .zoom'
        fitted = self.expect(zoom)['text']
        self.ctl('hover .live-board .map')
        self.ctl('wheel 45 0 meta')
        if self.expect(zoom)['text'] != fitted:
            raise AssertionError('A horizontal gesture zoomed the board')
        # Tern coalesces the rest of a wheel burst until the gesture settles.
        self.ctl('wheel 0 45 meta')
        self.expect(zoom, fitted, absent=True)
        self.ctl('key 0')
        self.expect(zoom, fitted)
        self.click(f'.sheet[title="{SWITCH}"]')
        emit(self.project, b'pass')
        self.click('.desktop-refresh')
        self.expect('.inspector-proof', '검사 명령 성공')
        self.shot('inspector')
        self.click('.inspector-details:not([disabled])')

        def observe(event: bytes, label: str) -> None:
            emit(self.project, event)
            self.click('.desktop-refresh')
            if event == b'gap':
                self.expect('.results-title', '대화가 길어')
            self.expect('.proof-summary', label)
            self.expect('.proof-summary', 'PRIVATE_ARGUMENT', absent=True)
            self.shot('proof-' + event.decode())

        child = '.results-context .task-row'
        observe(b'fail', '검사 명령 실패')
        self.expect(child, '오프라인 하위 작업')
        self.check_states()
        observe(b'plain', '검사 근거 없음')
        self.expect('.results-hero .results-badge', '새 결과')
        self.expect('.results-mark:not([aria-disabled])')
        self.result_title()
        observe(b'truncated', '검사 결과 미확인')
        self.expect('.results-hero .results-badge', '새 결과', absent=True)
        self.expect('.results-mark', absent=True)
        observe(b'gap', '검사 결과 미확인')
        self.expect(child, absent=True)

    def run(self) -> None:
        self.ctl('size 1080 740 1')
        self.ctl('reduce-motion on')
        self.delivery()
        self.picker_during_steer()
        self.models()
        second = self.project.with_name('나 프로젝트')
        self.switch_and_recheck(second)
        self.requests()
        self.proof()
        effects(self.project, ('send', FIRST), ('send', FIRST), ('send', '=> ' + AFTER),
                ('dequeue', 'queue.edit.row'), ('send', PICKER_TURN), ('send', DRAFT), ('level', 'high', 'idle'),
                ('activate', 'offline/cataly-oak', 'high', 'idle'), ('send', SWITCH))
        effects(second, ('send', OTHER), ('send', LOST))
        if (self.project.parent / 'speech-attempt').exists():
            raise AssertionError('Idle briefing attempted to start audio')
        print('PASS: native motion pause and restoration, busy steering and passive dictation, '
              'queued vs new echo, follow-up preview, original editor restoration, '
              'idle-only model and effort, cancel, project switch, read-only loss recovery, '
              'typed input waits, approval and check evidence, responsive result headings, '
              'current-turn verification and silent cross-project briefing')
