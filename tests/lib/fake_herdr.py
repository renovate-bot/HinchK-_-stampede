#!/usr/bin/env python3
"""tests/lib/fake_herdr.py — the one fake herdr (FAKE-1).

Every suite that boots the swarm through herdr runs this behind a shim
named `herdr` on PATH. State lives in $FAKE_HERDR_STATE (a JSON file:
workspaces / tabs / panes / agents / next_pane); every invocation is
appended to $FAKE_HERDR_LOG as one JSON argv line. Behavior differences
between suites are environment toggles, never local edits:

  FAKE_HERDR_REFUSE=<name-prefix>  agent start fails without registering
  FAKE_HERDR_REFUSE_KIND=<kind>    agent start of that kind fails without
                                   registering (the opencode launch
                                   failure of PUB-6 D3)
  FAKE_HERDR_PEND=<name-prefix>    start registers launch_pending and
                                   exits 1 (a hung launch)
  FAKE_HERDR_FAIL_LIST=1           agent list exits 1 — inconclusive
                                   registration evidence
  FAKE_HERDR_FAIL_WAIT=1           agent wait always exits 1
  FAKE_HERDR_PANE_TEXT             pane read returns this text
  FAKE_HERDR_WATCH_NOTE            pane run writes the supervisor-watch
                                   observation line to this path

Model rules that keep the seat suites honest:
  - pane ids are monotonic (next_pane): a closed pane's id is never
    reused, as real herdr never reuses one;
  - closing a pane removes the agents bound to it;
  - a pending or blocked agent never settles: agent wait and pane
    wait-output exit 1 while it holds the seat.
"""
import json
import os
import sys
from pathlib import Path


def main():
    state_path = Path(os.environ['FAKE_HERDR_STATE'])
    state = json.loads(state_path.read_text()) if state_path.exists() \
        else {'workspaces': [], 'tabs': [], 'panes': [], 'agents': []}
    a = sys.argv[1:]
    with Path(os.environ['FAKE_HERDR_LOG']).open('a') as log:
        log.write(json.dumps(a) + '\n')

    def option(flag, default=''):
        return a[a.index(flag) + 1] if flag in a else default

    def emit(value):
        state_path.write_text(json.dumps(state))
        print(json.dumps({'result': value}))

    def pane():
        number = state.get('next_pane', len(state['panes']) + 1)
        state['next_pane'] = number + 1
        return f'w1:p{number}'

    def agent_on_pane(pid):
        return next((v for v in state['agents'] if v.get('pane_id') == pid), None)

    def agent_settles(agent):
        return agent is not None \
            and not agent.get('launch_pending') \
            and agent.get('agent_status') != 'blocked'

    if a[:2] == ['integration', 'status']:
        print('agy installed; claude installed; opencode installed')
    elif a[:2] == ['workspace', 'list']:
        emit({'workspaces': state['workspaces']})
    elif a[:2] == ['workspace', 'create']:
        state['workspaces'].append(
            {'workspace_id': 'w1', 'cwd': option('--cwd'), 'label': option('--label')})
        emit({'workspace': {'workspace_id': 'w1'}})
    elif a[:2] == ['tab', 'list']:
        emit({'tabs': state['tabs']})
    elif a[:2] == ['tab', 'create']:
        tab = f'w1:t{len(state["tabs"]) + 1}'
        state['tabs'].append({'tab_id': tab, 'label': option('--label')})
        cwd = state['workspaces'][0]['cwd'] if state['workspaces'] else '/tmp'
        state['panes'].append({'pane_id': pane(), 'tab_id': tab, 'cwd': cwd})
        emit({'tab': {'tab_id': tab}})
    elif a[:2] == ['pane', 'list']:
        emit({'panes': state['panes']})
    elif a[:2] == ['pane', 'split']:
        base = next(p for p in state['panes'] if p['pane_id'] == option('--pane'))
        child = {'pane_id': pane(), 'tab_id': base['tab_id'], 'cwd': option('--cwd', base['cwd'])}
        state['panes'].append(child)
        emit({'pane': child})
    elif a[:2] == ['pane', 'close']:
        # Closing a pane kills the agents bound to it, as herdr does.
        pid = a[2]
        state['panes'] = [p for p in state['panes'] if p['pane_id'] != pid]
        state['agents'] = [g for g in state['agents'] if g.get('pane_id') != pid]
        emit({'closed': pid})
    elif a[:2] == ['pane', 'layout']:
        emit({'layout': {'panes': []}})
    elif a[:2] == ['pane', 'read']:
        text = os.environ.get('FAKE_HERDR_PANE_TEXT', '')
        if text:
            print(text)
        else:
            emit({})
    elif a[:2] == ['pane', 'run']:
        cmd = a[3] if len(a) > 3 else ''
        note = os.environ.get('FAKE_HERDR_WATCH_NOTE', '')
        if note and 'loop-bot-herd.sh' in cmd and cmd.rstrip().endswith('watch'):
            import shlex
            state_dir = ''
            for part in shlex.split(cmd):
                if part.startswith('STATE_DIR='):
                    state_dir = part.split('=', 1)[1]
            active = Path(state_dir) / 'active-map'
            Path(note).write_text(
                f"map={active.is_file()} hold={(Path(state_dir) / 'intake-hold').exists()} "
                f"body={active.read_text().strip() if active.is_file() else ''}\n")
        emit({})
    elif a[:2] == ['agent', 'list']:
        if os.environ.get('FAKE_HERDR_FAIL_LIST'):
            sys.exit(1)
        emit({'agents': state['agents']})
    elif a[:2] == ['agent', 'get']:
        agent = next((v for v in state['agents'] if v['name'] == a[2]), None)
        if agent is None:
            sys.exit(1)
        emit({'agent': agent})
    elif a[:2] == ['agent', 'wait']:
        if os.environ.get('FAKE_HERDR_FAIL_WAIT') == '1':
            sys.exit(1)
        agent = next((v for v in state['agents'] if v['name'] == a[2]), None)
        if not agent_settles(agent):
            sys.exit(1)
        emit({'waited': a[2]})
    elif a[:2] == ['pane', 'wait-output']:
        if not agent_settles(agent_on_pane(option('--pane'))):
            sys.exit(1)
        emit({'waited': option('--pane')})
    elif a[:2] == ['agent', 'start']:
        refuse = os.environ.get('FAKE_HERDR_REFUSE', '')
        refuse_kind = os.environ.get('FAKE_HERDR_REFUSE_KIND', '')
        pend = os.environ.get('FAKE_HERDR_PEND', '')
        if (refuse and a[2].startswith(refuse)) \
                or (refuse_kind and option('--kind') == refuse_kind):
            sys.exit(1)
        seat_pane = option('--pane')
        seat = {'name': a[2], 'agent': option('--kind'), 'pane_id': seat_pane,
                'agent_status': 'idle', 'workspace_id': 'w1',
                'cwd': next(p['cwd'] for p in state['panes'] if p['pane_id'] == seat_pane)}
        if pend and a[2].startswith(pend):
            seat['agent_status'] = 'blocked'
            seat['launch_pending'] = True
        state['agents'].append(seat)
        emit({'agent': seat})
        if seat.get('launch_pending'):
            sys.exit(1)
    else:
        emit({})


if __name__ == '__main__':
    main()
