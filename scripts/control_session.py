#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = []
# ///

# ─── How to run ───
# Loaded by xvfb-run -a python3 -I scripts/check-tern-chat.py target/Cataly --control
# ──────────────────

"""Native control session, staged peer observations, and opt-in frame capture."""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
import json
import os
from pathlib import Path
import shutil
import socket
from typing import Final, Protocol, TypedDict

EDITOR: Final = '.chat-form .message'
RECORD: Final = '.live-record'


class Node(TypedDict):
    text: str


class Element(TypedDict):
    path: str


class Animating(TypedDict):
    elements: list[str]


class Response(TypedDict, total=False):
    nodes: list[Node]
    png: str
    elements: list[Element]
    animating: Animating


class Expect(Protocol):
    def __call__(self, selector: str, text: str | tuple[str, ...] = '', *,
                 value: str | None = None, absent: bool = False) -> Node: ...


def isolate_speech(scratch: Path) -> None:
    """Record attempted autoplay without invoking the system audio service."""
    guard = scratch / 'speech-guard'
    guard.write_text(f'#!/bin/sh\n: > "{scratch}/speech-attempt"\nexit 1\n')
    guard.chmod(0o700)
    module = scratch / 'workspace/briefing.luau'
    source = module.read_text()
    for executable in ('/usr/bin/python3', '/usr/bin/espeak-ng', '/usr/bin/say'):
        if executable not in source:
            raise AssertionError(f'Cannot isolate briefing executable {executable}')
        source = source.replace(executable, str(guard))
    module.write_text(source)


def emit(project: Path, event: bytes) -> None:
    peer, = project.glob('.cataly-offline-omp-*.sock')
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as revisions:
        revisions.sendto(event, str(peer))


def effects(project: Path, *expected: tuple[str, ...]) -> None:
    """One invocation per project, counting even late or rejected native writes."""
    log, = project.glob('.cataly-offline-omp-*.count')
    actions = tuple(tuple(json.loads(line)) for line in log.read_text().splitlines() if line.startswith('['))
    if actions != expected:
        raise AssertionError(f'Unexpected consumer effects in {project}: {actions} != {expected}')


@dataclass(frozen=True, slots=True)
class ControlSession:
    project: Path
    ctl: Callable[[str], Response]
    expect: Expect
    click: Callable[[str], None]
    enter: Callable[[str, str], None]

    def shot(self, name: str) -> None:
        if folder := os.environ.get('CATALY_CAPTURE_DIR'):
            destination = Path(folder)
            destination.mkdir(mode=0o700, parents=True, exist_ok=True)
            scratch = self.project.parent
            png = (scratch / self.ctl('shot ' + name)['png']).resolve()
            if scratch not in png.parents:
                raise AssertionError(f'Capture outside the isolated workspace: {png}')
            shutil.copyfile(png, destination / f'{name}.png')

    def start(self, text: str) -> None:
        self.enter(EDITOR, text)
        self.expect('.chat-form .send:not([disabled])')
        self.ctl('key Control+Enter')
        self.expect(RECORD, (text, '기록 확인'))
        self.expect('.chat-form .stop')
