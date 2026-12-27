#!/usr/bin/python3 -I
# /// script
# requires-python = ">=3.10"
# dependencies = []
# ///

# ─── How to run ───
# Staged only by xvfb-run -a python3 -I scripts/check-tern-chat.py target/Cataly --control
# ──────────────────

"""Inert, explicitly advanced sessions on the existing acceptance peer's PTY."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sys
from typing import Final, TypeAlias

# The runner copies fixtures/omp as offline_fixture.py alongside this executable.
# -I excludes both the script directory and the project being exercised.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from offline_fixture import EDITOR, PICKER, Fixture, add, main, node, status

Json: TypeAlias = str | bool | int | float | None | list['Json'] | dict[str, 'Json']
EDIT: Final = 'queue.edit.row'


class ControlPeer(Fixture):
    """Keep one in-flight turn until a revision arrives, not until a timer fires."""

    effort = 'low'
    selected_effort = 'low'
    queued: str | None = None

    def open_surface(self, *messages: dict[str, Json]) -> None:
        if not self.revisions_bound:
            self.bind_revisions()
        super().open_surface(*messages)
        self.frame(add('model', node('effort', 'effort', {
            'role': 'omp.composer.model.effort', 'level': self.effort,
        })))

    def effect(self, *parts: Json) -> None:
        # Count attempts before validating the target, so duplicates after a
        # picker, queue or surface disappears cannot be silently ignored.
        self.counts.write(json.dumps(parts) + '\n')

    def receive(self, verb: bytes, value: dict[str, Json]) -> None:
        if verb == b'interrupt':
            self.effect('interrupt')
        if verb == b'e':
            action, target = value.get('act'), value.get('id')
            phase = 'busy' if self.running else 'idle'
            event = value.get('ev')
            if event == 'send':
                self.effect('send', value.get('text'))
            elif event == 'activate':
                self.effect('activate', value.get('item'), self.selected_effort, phase)
            elif event == 'action' and action == 'queue.edit':
                self.effect('dequeue', target)
                if target == EDIT and self.queued and value.get('sf') == self.surface:
                    self.editor(self.queued, ['del', 'queue'])
                    self.queued = None
                return
            elif event == 'action' and target == PICKER and action == 'level':
                self.effect('level', value.get('value'), phase)
            elif (event == 'action' and (target, action) not in (('model', 'status.model'), (PICKER, 'close'))
                  or event == 'select' and target != PICKER or event in ('edit', 'key', 'change', 'toggle')):
                self.effect('unexpected', event, target, action)
        super().receive(verb, value)

    def level(self) -> dict[str, str | list[dict[str, str]]]:
        return {'value': self.selected_effort, 'steps': [
            {'id': 'low', 'label': 'Low'}, {'id': 'high', 'label': 'High'},
        ]}

    def open_picker(self, kind: str) -> None:
        if kind == 'models' and not self.picker:
            self.selected_effort = self.effort
            self.show_picker(kind, self.level())
        else:
            super().open_picker(kind)

    def picker_event(self, value: dict[str, Json]) -> None:
        if self.picker == 'models':
            if value.get('ev') == 'action' and value.get('act') == 'level':
                level = value.get('value')
                if isinstance(level, str) and level in ('low', 'high'):
                    self.selected_effort = level
                    self.frame(['set', PICKER, {'level': self.level()}])
                return
            if value.get('ev') == 'activate' and value.get('item') == self.selected_model:
                self.effort = self.selected_effort
        super().picker_event(value)

    def close_picker(self, *ops: list[Json]) -> None:
        super().close_picker(*ops, ['set', 'effort', {'level': self.effort}])

    def editor(self, text: str, *before: list[Json]) -> None:
        self.frame(*before, ['set', EDITOR, {'text': text, 'cursor': len(text.encode())}])

    def start(self, text: str, *before: list[Json]) -> None:
        self.turn += 1
        self.running = True
        if sys.platform == 'linux' and any(key.upper().startswith('MIMALLOC_') for key in os.environ):
            self.effect('unexpected mimalloc environment in held offline OMP')
        status(True)
        self.echo(text, *before)
        self.deadline = None

    def send(self, text: str) -> None:
        if not self.running:
            self.start(text)
            return
        if self.queued:
            return
        self.queued = text
        after = text.startswith('=> ')
        kind = 'follow-up' if after else 'steering'
        pill = node('pill', 'row', {
            'role': 'omp.queue.item', 'title': 'After yield' if after else 'Steering',
        }, [
            node('direction', 'icon', {'role': f'omp.queue.icon.{kind}', 'name': 'clock' if after else 'send'}),
            node('body', 'text', {'text': text.removeprefix('=> ')}),
            node(EDIT, 'row', {'role': 'omp.queue.edit', 'actions': {'click': 'queue.edit'}}, [
                node('edit.label', 'text', {'text': 'Edit'}),
            ]),
        ])
        self.frame(add('dock', node('queue', 'col', {'role': 'omp.queue'}, [pill]), 'composer'))

    def evidence(self, command: str, failed: bool = False) -> None:
        props: dict[str, Json] = {'role': 'omp.tool.bash', 'name': 'bash', 'command': command,
                                  'status': 'error' if failed else 'done'}
        if failed:
            props['exit'] = 1
        self.frame(add(f'a{self.turn}', node(f'check.{self.turn}.{failed}', 'tool', props)))

    def peer_event(self, event: bytes) -> None:
        if event == b'consume' and self.queued:
            self.start(self.queued.removeprefix('=> '), ['del', 'queue'],
                       ['set', f'a{self.turn}.text', {'stream': False}])
            self.queued = None
        elif event == b'clear':
            self.editor('')
        elif event == b'finish' and self.running:
            self.finish(False)
        elif event == b'lose' and self.queued:
            self.queued, self.running = None, False
            super().peer_event(b'replace')
        elif event == b'approval':
            card = node('request', 'card', {'role': 'omp.approval'}, [
                node('choice', 'list', {'role': 'omp.approval.choices'}),
            ])
            self.frame(add('dock', node('dialog', 'col', {'role': 'omp.dock.dialog'}, [card]), 'composer'))
            super().peer_event(b'waiting')
        elif event == b'question':
            # The same blocked PTY state; only the typed native prompt changes.
            self.frame(['del', 'request'], add('dialog', node('ask', 'card', {'role': 'omp.ask.card'}, [
                node('question', 'md', {'role': 'omp.ask.question', 'text': 'PRIVATE_QUESTION'}),
            ])))
        elif event == b'answered':
            self.frame(['del', 'dialog'])
            if self.running:
                status(True)
            else:
                super().peer_event(b'idle')
        elif event == b'pass':
            self.evidence('pytest')
        elif event == b'fail':
            self.frame(add('main', self.child_node('이전 작업의 응답')))
            self.evidence('pytest tests/PRIVATE_ARGUMENT.py', failed=True)
        elif event == b'plain':
            self.turn += 1
            self.echo('새 요청', settled='complete')
            self.evidence('echo pytest')
        elif event == b'truncated':
            self.frame(['set', f'a{self.turn}', {'truncated': True}])
        elif event == b'gap':
            # A real check and child remain visible in the prefix, but the latest turn is cut.
            self.frame(*(add('main', node(f'gap.{i}', 'row'), before=f'u{self.turn}') for i in range(128)))
        else:
            super().peer_event(event)


if __name__ == '__main__':
    main(ControlPeer)
