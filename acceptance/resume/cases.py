"""The cases of acceptance/resume.sh: which machine is saved by which engine and resumed by
which, what is expected of it, and what counts as right. Called by resume.sh."""
import argparse
import hashlib
import json
import os
import random
import re
import shutil
import struct
import subprocess
import sys
import threading
import time
from dataclasses import dataclass

BARE, LINUX = 'bare metal', 'Linux'
RAM_MB = {BARE: 128, LINUX: 192}
POWER = {'+': 'on', '-': 'off', '0': 'never on yet', '~': 'on and off'}


@dataclass
class Release:
    tag: str
    answer: str  # loads or refused
    stale: bool  # files open for writing answer ESTALE
    run: bool


@dataclass
class Case:
    engines: list  # the one that saves first, then each that resumes
    build: str
    guest: str
    plan: str  # a letter for each core but the first
    answer: str = 'loads'  # or refused, or either
    stale: bool = False
    other_id: bool = False  # the session gets the id of a build that nobody knows
    number: int = 0

    @property
    def cores(self):
        return len(self.plan) + 1

    @property
    def name(self):
        others = ', '.join(POWER[letter] for letter in self.plan)
        cores = '1 core' if self.cores == 1 else f'{self.cores} cores ({others})'
        rest = ', with another id' * self.other_id + f' #{self.number}' * (self.number > 0)
        return f"{' -> '.join(self.engines)}, {self.build}, {self.guest}, {cores}{rest}"


def read_releases(path):
    releases = []
    for line in open(path):
        words = line.split('#')[0].split()
        if not words:
            continue
        if len(words) < 2 or words[1] not in ('loads', 'refused') or set(words[2:]) - {'open-for-writing=ESTALE', 'not-run'}:
            sys.exit(f'{path}: not understood: {line.strip()}')
        releases.append(Release(words[0], words[1], 'open-for-writing=ESTALE' in words, 'not-run' not in words))
    return releases


def choose(mode, releases, builds, linux):
    loads = [r for r in releases if r.run and r.answer == 'loads']
    refused = [r for r in releases if r.run and r.answer == 'refused']
    newest = next((r for r in releases if r.answer == 'loads'), None)
    this = Release('this', 'loads', False, True)
    cases = []
    for build in builds:
        by_path = build == 'web'  # resume-from.txt
        if mode == 'chain':
            for release in loads:
                for guest in [BARE] + [LINUX] * linux:
                    for plan in '', '+':
                        cases.append(Case([release.tag, 'this', 'this', 'this'], build, guest, plan, stale=release.stale and not by_path))
            continue
        everything = mode == 'release'
        # The newest and the oldest that load; the ones between them wait for a release.
        savers = loads if everything else [r for r in loads if r in (loads[0], loads[-1])]
        plans = ['', '+', '-', '0']
        rounds = [plans]
        if everything:
            rounds = [['', '+', '+-0'], ['', '-', '0~+'], ['', '0', '++-'], ['', '~', '-0+'], ['', '+', '~~~']]
        for number, plans in enumerate(rounds, 1):
            for saver in savers + [this]:
                for plan in plans:
                    cases.append(Case([saver.tag, 'this'], build, BARE, plan, number=number * everything))
        if linux:
            for release in (savers if everything else savers[:1]) + [this]:
                for number, plans in enumerate([['', '+', '+++'], ['', '-', '+-+']] if everything else [['', '+']], 1):
                    for plan in plans if everything or release != this else ['-']:
                        cases.append(Case([release.tag, 'this'], build, LINUX, plan, stale=release.stale and not by_path, number=number * everything))
        cases += [Case([release.tag, 'this'], build, BARE, '+', 'refused') for release in (refused if everything else refused[:1])]
        if newest:
            cases.append(Case(['this', newest.tag], build, BARE, '+', 'either'))
            cases.append(Case([newest.tag, 'this'], build, BARE, '+', 'refused', other_id=True))
    return cases


class Wrong(Exception):
    pass


class WrongBefore(Wrong):
    """An earlier release's own fault, before its machine was saved."""


class Runner:
    def __init__(self, options):
        self.options = options

    def config(self, case, folder):
        ram = RAM_MB[case.guest]
        if case.guest == BARE:
            shutil.copy2(self.options.guest, folder + '/guest.bin')
            text = f'version: 1, machine: "aarch64", memory_size: {ram}, kernel: "guest.bin", consoles: 1, drive0: {{ file: "disk.img", readonly: false }}'
            disk = 256 << 10
        else:
            os.symlink(self.options.pack, folder + '/pack')
            os.mkdir(folder + '/workspace')
            text = (f'version: 1, machine: "aarch64", memory_size: {ram}, kernel: "pack/Image", consoles: 1, '
                    'cmdline: "console=hvc0 root=/dev/vda ro loglevel=4 rcupdate.rcu_cpu_stall_timeout=10 init=/init", '
                    'drive0: { file: "pack/rootfs.img" }, drive1: { file: "disk.img" }')
            disk = 64 << 20
        with open(folder + '/config', 'w') as file:
            file.write('{ ' + text + ' }\n')
        with open(folder + '/disk.img', 'wb') as file:
            file.truncate(disk)

    def host(self, case, folder, step, engine, *arguments):
        """Runs one machine to its end; its lines are kept in FOLDER/STEP.log."""
        host = [f'{self.options.hosts}/{engine}-{case.build}']
        if case.build == 'web':  # a folder with what a page loads
            host = ['node', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'web.mjs'), *host]
        command = [*host, '-plan', case.plan, '-limit', '120' if case.guest == BARE else '300', '-arg', '-smp', '-arg', str(case.cores), *arguments]
        path = f'{folder}/{step}.log'
        with open(path, 'wb') as log:
            process = subprocess.Popen(command, cwd=folder, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
            try:
                status = process.wait(timeout=400)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
                status = 'killed after 400 s'
        with open(path, errors='replace') as log:
            return Run([re.sub(r'^\[ *[0-9.]+\] ', '', line.rstrip('\n')) for line in log], status)

    def run(self, case, folder):
        """Returns what is worth saying about a case that is right; raises Wrong."""
        again = ''
        for number in range(3):
            try:
                return self.attempt(case, folder, number) + again
            except WrongBefore as error:
                # Nobody can repair that, and it says nothing of this engine: another machine.
                last, again = error, f'{again}; not the first machine, since {error}'
        raise last

    def attempt(self, case, folder, number):
        shutil.rmtree(folder, ignore_errors=True)
        os.makedirs(folder)
        self.config(case, folder)
        moments = random.Random(f'{self.options.seed}/{case.name}' + f'/{number}' * (number > 0))
        facts = []
        # A machine of this build goes on after the save, and is looked at to its end like the
        # one that is resumed. Not one of an earlier release: nobody can repair that. Nor
        # Linux: the one that is resumed needs the shared folder as it was.
        goes_on = case.engines[0] == 'this' and case.guest == BARE
        session = saved = None
        for step, engine in enumerate(case.engines[:-1]):
            after = moments.randrange(2000)
            arguments = ['-save', f'{step}.snap', '-after', str(after)]
            arguments += ['-copy', 'disk.img=disk.saved'] if goes_on else ['-stop']
            if session:
                arguments += ['-resume', session]
                before = checksum(f'{folder}/{session}')
            run = self.host(case, folder, f'{step}-save', engine, *arguments)
            if session:
                run.look(f'{engine} resumed the machine and saved it again', saved, ended=False)
                if checksum(f'{folder}/{session}') != before:
                    raise Wrong(f'the session that {engine} resumed is another file now')
            elif goes_on:
                run.look('the machine that was saved and went on', None, ended=True)
            else:
                try:
                    run.look(f'{engine}, before the save', None, ended=False)
                except Wrong as error:
                    raise error if engine == 'this' else WrongBefore(error)
            saved = run.saved()
            run.look_at_list(engine, saved.id, saves=True)
            facts.append(f'saved after {after} ms' + (f', {run.written()}' if step else f', id {saved.id}'))
            if step + 2 == len(case.engines) and step and sys.platform == 'darwin' and case.build != 'web' and run.pages_read() == RAM_MB[case.guest]:
                raise Wrong('the save of a resumed machine did not clone its session: the way that iOS saves was not tried')
            if session:
                os.unlink(f'{folder}/{session}')
            session = f'{step}.snap'
            if goes_on:
                os.replace(folder + '/disk.saved', folder + '/disk.img')
        if case.other_id:
            change_id(f'{folder}/{session}')
        engine = case.engines[-1]
        run = self.host(case, folder, 'resume', engine, '-resume', session)
        refused = run.refused()
        if case.answer == 'refused' or case.answer == 'either' and refused:
            if refused != 'SnapshotFromOtherBuild' or run.status != 1 or run.guest_lines():
                raise Wrong(f'{engine} had to refuse the session before the guest runs, and ' + (
                    f'ended with {refused or "status " + str(run.status)}' if not run.guest_lines() else 'let it run'))
            facts.append('refused')
        else:
            run.look('after the resume', saved, ended=True)
            if case.guest == LINUX:
                run.look_at_open_file(case.stale)
        run.look_at_list(engine, read_id(f'{folder}/{session}'), loads=not refused)
        for name in os.listdir(folder):  # of a case that is right only the logs stay
            if name.endswith(('.snap', '.img', '.saved')):
                os.unlink(f'{folder}/{name}')
        return ', '.join(facts)


@dataclass
class Saved:
    id: str
    tick: int


class Run:
    def __init__(self, lines, status):
        self.lines, self.status = lines, status

    def find(self, pattern):
        return next((found for line in self.lines if (found := re.search(pattern, line))), None)

    def refused(self):
        found = self.find(r'error: (?:tinyarm: )?(Snapshot\w+)')
        return found and found[1]

    def guest_lines(self):
        return [line for line in self.lines if not re.match(r'HOST |error: |tinyarm: |/|\s|$', line)]

    def saved(self):
        found = self.find(r'^HOST saved: .* id (\w+), tick (\d+)')
        if not found:
            raise Wrong('the machine was not saved')
        return Saved(found[1], int(found[2]))

    def pages_read(self):
        found = self.find(r'(\d+) of \d+ MB RAM read')
        return found and int(found[1])

    def written(self):
        found = self.find(r'snapshot saved: (\d+ MB) written')
        return f'{found[1]} written' if found else 'saved again'

    def look(self, when, saved, ended):
        """Raises what is wrong with the run. `saved`: what it was resumed from."""
        for line in self.lines:
            if line.startswith(('WRONG ', 'HOST WRONG ')):
                raise Wrong(f"{when}: {line.split('WRONG ', 1)[1]}")
        if self.refused():
            raise Wrong(f'{when}: refused with {self.refused()}, and this session has to load')
        said = self.guest_lines()
        last = f'its last line: {said[-1]}' if said else 'the guest said nothing'
        engine = self.find(r'^(?:error: |tinyarm: (?!snapshot saved))(.*)')
        if engine:
            last += f'; the engine: {engine[1]}'
        if not self.find(r'^HOST saved' if not ended else r'^DONE$') or self.status != 0:
            raise Wrong(f'{when}: it did not come to its end (status {self.status}); {last}')
        first = self.find(r'^tick (\d+)')
        if saved and not saved.tick <= int(first[1]) <= saved.tick + 3000:
            raise Wrong(f"{when}: the guest's clock was at {saved.tick} ms when it was saved and is at {first[1]} ms now")
        clock = self.find(r'^HOST clock: guest ([0-9.]+) s, outside ([0-9.]+) s')
        if ended:
            guest, outside = float(clock[1]), float(clock[2])
            if outside < 3 or abs(guest - outside) > outside / 10:
                raise Wrong(f"{when}: {outside} s outside were {guest} s in the guest")

    def look_at_open_file(self, stale):
        found = self.find(r'^FACT open-for-writing (.*)')
        answer, expected = found and found[1], 'ESTALE' if stale else 'goes on'
        if answer != expected:
            raise Wrong(f'after the resume: a file that was open for writing: {answer}, expected: {expected} (resume-from.txt)')

    def look_at_list(self, engine, id, saves=False, loads=True):
        """What the wasm says it loads, it has to load, and it has to say what it saves: a page
        decides by that. Releases up to v1.7.14 say nothing, nor does a library."""
        found = self.find(r'^HOST loads: (.*)')
        ids = re.findall(r'\b[0-9a-f]{16}\b', found[1]) if found else []
        if found and not ids and engine == 'this':
            raise Wrong("this tree's tinyarm.wasm does not say which sessions it loads (its section tinyarm.snapshots)")
        if not ids:
            return
        if saves and ids[0] != id:
            raise Wrong(f'the wasm of {engine} says that it saves sessions with the id {ids[0]}, and this one has {id}')
        if loads != (id in ids):
            raise Wrong(f"the wasm of {engine} {'loads' if loads else 'refuses'} a session with the id {id}, and says that it loads {', '.join(ids)}")


def read_id(path):
    with open(path, 'rb') as file:
        return f"{struct.unpack('<8xQ', file.read(16))[0]:016x}"


def change_id(path):
    with open(path, 'r+b') as file:
        file.seek(8)
        last = file.read(1)[0]
        file.seek(8)
        file.write(bytes([last ^ 1]))


def checksum(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as file:
        while block := file.read(1 << 20):
            digest.update(block)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser()
    for name in 'hosts', 'guest', 'pack', 'work', 'releases', 'coming', 'mode', 'only', 'builds', 'seed', 'again':
        parser.add_argument('--' + name, default='')
    parser.add_argument('--jobs', type=int)
    parser.add_argument('--list', action='store_true')
    options = parser.parse_args()
    releases = [release for release in read_releases(options.releases) if release.tag != options.coming]
    cases = [case for case in choose(options.mode, releases, options.builds.split(), bool(options.pack))
             if options.only in case.name]
    if options.list:
        for case in cases:
            print(case.name)
        return 0
    if not cases:
        sys.exit(f'no case has "{options.only}" in its name')
    runner = Runner(options)
    turn = threading.Condition()
    # A machine with more than two cores has the host for itself. These come last, so that
    # nobody waits for the host in between.
    waiting = sorted(enumerate(cases), key=lambda numbered: numbered[1].cores > 2)
    free, failed = [options.jobs], []
    started = time.monotonic()

    def share_of(case):
        return min(options.jobs, 1 if case.cores <= 2 else 2)

    def worker():
        while True:
            with turn:
                turn.wait_for(lambda: not waiting or free[0] >= share_of(waiting[0][1]))
                if not waiting:
                    return
                number, case = waiting.pop(0)
                share = share_of(case)
                free[0] -= share
            began, folder = time.monotonic(), f'{options.work}/{number:03d}'
            try:
                word, text = 'ok   ', runner.run(case, folder)
            except Wrong as error:
                word, text = 'FAIL ', str(error)
            except Exception as error:  # a file that is not there, a line that is not understood
                word, text = 'FAIL ', f'the test itself: {type(error).__name__}: {error}'
            with turn:
                free[0] += share
                if word != 'ok   ':
                    failed.append((case, folder, text))
                print(f'{word} {case.name}: {text} [{time.monotonic() - began:.0f} s]', flush=True)
                turn.notify_all()

    workers = [threading.Thread(target=worker) for _ in range(options.jobs)]
    for thread in workers:
        thread.start()
    for thread in workers:
        thread.join()
    for case, folder, text in failed:
        for name in sorted(os.listdir(folder)):
            if name.endswith('.log'):
                with open(f'{folder}/{name}', errors='replace') as log:
                    lines = log.readlines()
                if len(lines) > 60:
                    lines[30:-30] = ['...\n']
                print(f'---- {case.name}: {name}')
                print(''.join(lines), end='')
    seconds = f'{time.monotonic() - started:.0f} s'
    if failed:
        case, _, text = failed[0]
        more = f' (and {len(failed) - 1} more)' if len(failed) > 1 else ''
        print(f'Again: {options.again} --only {json.dumps(case.name)}')
        print(f'TINYARM_RESUME_FAIL {len(failed)} of {len(cases)}, seed {options.seed}: {case.name}: {text}{more}')
        return 1
    print(f'TINYARM_RESUME_OK {len(cases)} cases in {seconds}, seed {options.seed}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
