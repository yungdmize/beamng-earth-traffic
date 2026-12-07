"""Which in-game suites a change needs (owner 2026-12-04: "when changes are made, only run tests related to said
change. When we do a full version release we can re-run all tests before launch").

    python tools/harness/pick.py                 # changes since the merge base with origin/main, plus uncommitted
    python tools/harness/pick.py --since REF     # changes since REF
    python tools/harness/pick.py --why           # each suite with the change that picked it
    python tools/harness/pick.py --release       # every suite (a version release)
    python tools/harness/run.py --changed --asked  # select, then run them in one batch

Every suite loads the whole mod, so no trace can say which suite a mod file affects: this is a hand-made map from
files to areas and from areas to suites, made to pick too much rather than too little:
  - a changed file that no rule below matches selects EVERY suite (a new module must be added to FILE_AREAS;
    tests/py/test_pick.py fails until it is), and a suite with no area runs on every mod change;
  - any change to mod/ or mod_dev/ runs SMOKE;
  - any change that can move, swap or draw a car (SAFETY_AREAS) runs the hard-rule checks (SAFETY: the player must
    never touch a model car, Aidan 2026-12-04), whichever area it is in;
  - a suite whose own steps changed runs (suites.py and the probe files it embeds are compared as the steps they
    build, at the base and now), and so does a new suite;
  - config.lua: the tunables whose lines changed are looked up in the modules that read them, and those modules'
    areas count; a changed line with no tunable name in it counts as every area.
"""
import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import io

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))

EXT = 'mod/lua/ge/extensions/hwTraffic/'
DEV = 'mod_dev/lua/ge/extensions/hwTrafficDev/'

# file pattern -> areas. First match wins. [] = no in-game suite (offline tests cover it). 'ALL' = every suite.
FILE_AREAS = [
    # hub modules: they run every frame and touch every part
    (EXT + 'main.lua', ['core', 'swap', 'sim', 'looks', 'data', 'perf']),
    (EXT + 'config.lua', ['CONFIG']),   # resolved per changed tunable, see config_areas()
    (EXT + 'model.lua', ['core', 'sim']),
    (EXT + 'cars.lua', ['core', 'sim', 'swap']),
    (EXT + 'world.lua', ['core', 'swap', 'world']),
    (EXT + 'diag.lua', ['core']),
    (EXT + 'recorder.lua', ['core']),           # the recorder feeds the checkers' bounce / sky / no-ground
    (EXT + 'geo.lua', ['road', 'sim']),
    # the physics cars, swaps and the tiers (who is a soft body)
    (EXT + 'tiers.lua', ['swap', 'perf']),
    (EXT + 'real.lua', ['swap', 'perf']),
    (EXT + 'match.lua', ['swap']),
    (EXT + 'fleet.lua', ['swap']),
    (EXT + 'motion.lua', ['swap']),
    (EXT + 'earthcompat.lua', ['swap']),
    (EXT + 'contactguard.lua', ['swap', 'looks']),   # draw-side guard: hides a model the player is about to reach
    (EXT + 'obstacles.lua', ['swap', 'sim']),       # vehicles not ours block their lanes, no stand-in on them (#63, #66)
    (EXT + 'gpsarrows.lua', ['looks']),          # GPS route arrows kept off the model cars (#89)
    ('mod/lua/vehicle/*', ['swap', 'core']),
    # the traffic model
    (EXT + 'micro.lua', ['sim', 'perf']),
    (EXT + 'macro.lua', ['sim']),
    (EXT + 'driverpool.lua', ['sim']),
    (EXT + 'scenarios.lua', ['sim']),          # main calls scenarios.update every sim step (ramp shares, surges)
    # how cars look (models, LODs, fades, paints, far shapes)
    (EXT + 'puppets.lua', ['looks', 'perf']),
    (EXT + 'nearmodels.lua', ['looks', 'perf']),
    (EXT + 'nearbuild.lua', ['looks']),
    (EXT + 'daetrim.lua', ['looks']),
    (EXT + 'meshlod.lua', ['looks']),
    (EXT + 'fade.lua', ['looks']),
    (EXT + 'shapes.lua', ['looks']),
    (EXT + 'paints.lua', ['looks']),
    (EXT + 'impostors.lua', ['looks', 'perf']),
    (EXT + 'lineup.lua', ['looks']),
    (EXT + 'lampglow.lua', ['looks']),          # model-car lamps as glows (0.11.0, issue #40)
    # capture: in the per-frame draw path (main: not capture.running() and nearmodels.canDraw), moves the player,
    # and takes the lod0 / lod1 / materials screenshots
    (EXT + 'capture.lua', ['looks', 'core']),
    ('mod/art/*', ['looks']),
    # where the road and its lanes are
    (EXT + 'corridor.lua', ['road', 'sim']),
    (EXT + 'ground.lua', ['road']),
    (EXT + 'lanefix.lua', ['road', 'unbuilt']),
    (EXT + 'navgap.lua', ['road']),
    (EXT + 'earthroads.lua', ['road', 'data']),
    (EXT + 'mapstream.lua', ['data']),
    (EXT + 'earthroutes.lua', ['road', 'data']),
    # loading traffic data and moving it with the player
    (EXT + 'corridorLoad.lua', ['data']),
    (EXT + 'usdata.lua', ['data']),
    (EXT + 'stream.lua', ['data']),
    (EXT + 'flowdefaults.lua', ['data']),
    (EXT + 'worldflow.lua', ['data']),
    ('mod/hwTraffic/*', ['data']),
    # the game's own traffic off our highways
    (EXT + 'worldtraffic.lua', ['world']),
    (EXT + 'tdscompat.lua', ['world', 'swap']),     # beside Traffic driver styles: unpark out of sight, its mod cars
    (EXT + 'signals.lua', ['world']),               # (our build) the game's traffic lights for our model cars
    # BeamNG.Earth's distant traffic lights off on our highways (0.11.0)
    (EXT + 'earthlights.lua', ['earthlights']),
    # menus, windows, reports, stats: smoke loads them; the report button is checked by hand (CLAUDE.md)
    (EXT + 'debugui.lua', ['ui']),
    (EXT + 'debugmap.lua', ['ui']),
    (EXT + 'overlays.lua', ['ui']),
    (EXT + 'pausetab.lua', ['ui']),
    (EXT + 'report.lua', ['ui']),
    (EXT + 'feedback.lua', ['ui']),
    (EXT + 'stats.lua', ['ui', 'welcome']),
    (EXT + 'welcome.lua', ['ui', 'welcome']),
    (EXT + 'uiplay.lua', ['ui']),               # back to the driving screen after our loading-screen cover
    (EXT + 'scrub.lua', ['ui']),
    (EXT + 'helper.lua', ['ui']),
    (EXT + 'helperinstall.lua', ['ui']),
    (EXT + 'probes.lua', ['probes']),
    ('mod/ui/*', ['ui']),
    ('mod/lua/ge/extensions/core/input/*', ['ui']),     # key bindings (the report hotkey)
    ('mod/settings/*', ['ui']),
    ('mod/scripts/*', ['core']),
    ('mod/*.md', []),
    ('mod/*.json', ['core']),
    # the harness itself (game side and runner)
    ('mod_dev/scripts/*', ['core']),
    (DEV + 'harness.lua', ['core']),
    (DEV + 'tele.lua', ['core']),
    (DEV + 'autopilot.lua', ['drive']),
    (DEV + 'perf.lua', ['perf']),
    ('tools/harness/run.py', ['core']),
    ('tools/harness/mailbox.py', ['core']),
    ('tools/harness/local.example.json', ['core']),
    # suites.py and the probe files it embeds: compared as built steps (changed_suites), so no area here
    ('tools/harness/suites.py', []),
    ('tools/harness/*.lua', []),
    # read finished runs only: re-check old runs with run.py --check <run>, no game needed
    ('tools/harness/checkers.py', []),
    ('tools/harness/report.py', []),
    ('tools/harness/*_report.py', []),
    ('tools/harness/pick.py', []),
    ('tools/harness/__init__.py', []),
    # the coverage map website (docs/map/): reads shipped data, writes nothing the game loads
    ('tools/build_coverage_map.py', []),
    # builders of shipped data (git-ignored output such as mod/hwTraffic/us/ is invisible to the diff)
    ('tools/build_*.py', ['data']), ('tools/usdata/*', ['data']),
    # everything outside the mod: no game
    ('tests/*', []), ('tools/*', []), ('docs/*', []), ('.github/*', []), ('helper/*', []), ('*.md', []),
    ('.luacheckrc', []), ('.gitignore', []), ('dist/*', []), ('scripts/*', []),
]

SMOKE = ['smoke']
# Hard rule (Aidan, 2026-12-04): the player must never touch a model car. Run on every change that can move, swap or
# draw a car. contact-* come with PR #32; names not in suites.py are left out with a note.
SAFETY = ['contact-i405', 'phase']
SAFETY_AREAS = {'core', 'swap', 'sim', 'looks', 'road', 'data', 'world', 'drive'}

# area -> suites. Each suite is in at least one area (tests/py/test_pick.py checks).
AREA_SUITES = {
    'core': ['smoke', 'reload', 'i405-quick', 'i405-busy', 'i405-reload'],
    'swap': ['swap-stress', 'i405-busy', 'crash-hold', 'grade-swaps', 'lod-cycle', 'drive-shoulder-jam',
             'drive-median-jam', 'perf-pool', 'semi-hitch', 'chaos-i405', 'contact-i405', 'contact-noon', 'phase',
             'jitter-i405', 'teleport-sweep', 'contact2-i405', 'contact2-tour', 'contact2-tour-a',
             'contact2-tour-b'],
    'sim': ['drive-i405', 'drive-i405-noon', 'drive-i405-early', 'drive-i5-am', 'stall-i405', 'drive-shoulder-jam',
            'drive-median-jam', 'jitter-i405', 'long-i405', 'contact-noon'],
    'looks': ['materials', 'lod0', 'lod1', 'lod-cycle', 'drive-i405-night', 'perf-parked', 'perf-parts',
              'jitter-i405', 'first-load', 'diag-paint'],
    'road': ['audit-i90', 'audit-i405', 'audit-i40-abq', 'audit-i40-hops', 'gap-i90', 'structures', 'bridge-ramps',
             'drive-ut-i80', 'drive-ut-i215', 'drive-i5-lanes', 'lanes-i405', 'lanes-ut-i80', 'lanes-i5',
             'diag-ut-edges', 'diag-i405-edges', 'grade-swaps', 'diag-ramps-i405', 'diag-ramps-ut-i80',
             'diag-lanefix-ut-i80', 'diag-reach-ak2', 'diag-reach-i405', 'diag-reach-quick',
             'diag-routes-ak2', 'diag-routes-ak2-ai', 'diag-routes-ak2-cost',
             'diag-routes-ak2-off', 'diag-extend-ak2',
             'drive-i405-routes', 'drive-i405-4min'],
    'data': ['load-i405', 'first-load', 'teleport-sweep', 'beside-road', 'drive-i90', 'long-i405', 'i405-reload',
             'drive-ut-i80', 'i405-nightly'],
    'world': ['world-traffic', 'beside-road'],
    'unbuilt': ['unbuilt-la-i110', 'unbuilt-i405-control'],
    'earthlights': ['earthlights-night-i405'],
    'drive': ['drive-i405', 'drive-i90', 'swap-stress', 'perf-drive', 'perf-i405-drive', 'contact-i405', 'release-smoke'],
    'perf': ['perf-parked', 'perf-drive', 'perf-i405', 'perf-i405-drive', 'perf-pool', 'perf-parts', 'perf-probe',
             'first-load', 'first-load-old'],
    'probes': ['probes'],
    'mirror': ['mirror'],
    'ui': [],
    'welcome': ['welcome'],
}
# never picked by a change, and left out of --release: setup-only suites to look round by hand
MANUAL = {'setup', 'i405-setup', 'frames-i405'}   # frames-i405: diagnostic trace, no pass/fail


def git(*args):
    return subprocess.run(['git', '-C', ROOT] + list(args), capture_output=True, text=True, check=True).stdout


def base_ref(since=None):
    if since:
        return git('rev-parse', since).strip()
    for ref in ('origin/main', 'main'):
        try:
            return git('merge-base', 'HEAD', ref).strip()
        except subprocess.CalledProcessError:
            pass
    raise SystemExit('no origin/main or main to compare with: pass --since REF')


def changed_files(base):
    """Files changed since base: commits, staged, unstaged and untracked."""
    out = set(git('diff', '--name-only', base).split('\n'))
    out |= set(git('ls-files', '--others', '--exclude-standard').split('\n'))
    return sorted(f for f in out if f)


def areas_of(path):
    for pat, areas in FILE_AREAS:
        if fnmatch.fnmatch(path, pat):
            return areas
    return None


_KEYS = re.compile(r'(?:^|[\s,{.])([A-Za-z_][A-Za-z0-9_]*)\s*=(?!=)')


def config_areas(base):
    """Areas for a config.lua change: each changed tunable's readers' areas. (areas, notes)"""
    diff = git('diff', '-U0', base, '--', EXT + 'config.lua')
    keys, unknown = set(), []
    for ln in diff.split('\n'):
        if not ln or ln[0] not in '+-' or ln.startswith(('+++', '---')):
            continue
        body = ln[1:]
        code = body.split('--', 1)[0]
        if not code.strip():
            continue        # a comment-only line
        names = [k for k in _KEYS.findall(code) if k not in ('M', 'local', 'return')]
        if names:
            keys.update(names)     # every name on the line (a preset: High = { nearCap = 28, ... })
        else:
            unknown.append(body.strip())
    if unknown:
        return {'ALL'}, [f'config.lua: a changed line with no tunable name ({unknown[0][:60]!r}): every area']
    areas, notes = set(), []
    for k in sorted(keys):
        if k in ('VERSION', 'GIT_SHA'):
            notes.append(f'config.lua: {k} (no behaviour)')
            continue
        readers = set()
        for d, pre in ((os.path.join(ROOT, EXT), EXT), (os.path.join(ROOT, DEV), DEV)):
            for f in sorted(os.listdir(d)):
                if f.endswith('.lua') and f != 'config.lua':
                    with open(os.path.join(d, f), encoding='utf-8') as fh:
                        if re.search(r'\b' + re.escape(k) + r'\b', fh.read()):
                            readers.add(pre + f)
        # a tunable taken out: the modules that read it at the base
        try:
            for ln in git('grep', '-l', '-w', k, base, '--', EXT, DEV).split('\n'):
                if ln and not ln.endswith('/config.lua'):
                    readers.add(ln.split(':', 1)[1])
        except subprocess.CalledProcessError:
            pass        # no match
        readers = sorted(readers)
        if not readers:
            return {'ALL'}, [f'config.lua: {k} is read by no module by name (built name?): every area']
        for r in readers:
            areas |= set(areas_of(r) or ['ALL'])
        notes.append(f"config.lua: {k} read by {', '.join(os.path.basename(r) for r in readers)}")
    return areas, notes


def _load_suites(tree):
    """SUITES of a tools/harness folder (its suites.py reads the probe files beside it)."""
    sys.path.insert(0, tree)
    try:
        sys.modules.pop('suites', None)
        sys.modules.pop('harness.suites', None)
        import importlib
        mod = importlib.import_module('suites')
        return mod.SUITES
    finally:
        sys.path.remove(tree)
        sys.modules.pop('suites', None)


def _steps_key(suite):
    return json.dumps(suite, sort_keys=True, default=str)


def suites_at(ref):
    """SUITES as they were at ref (None if they cannot be built there)."""
    try:
        data = subprocess.run(['git', '-C', ROOT, 'archive', ref, 'tools/harness', 'mod'], capture_output=True,
                              check=True).stdout
    except subprocess.CalledProcessError:
        return None
    with tempfile.TemporaryDirectory() as tmp:
        with tarfile.open(fileobj=io.BytesIO(data)) as tf:
            tf.extractall(tmp)
        cwd = os.getcwd()
        try:
            os.chdir(tmp)       # suites.py may read mod/ files (the LOD 1 builder hash) relative to the repo
            return _load_suites(os.path.join(tmp, 'tools', 'harness'))
        except Exception:       # noqa: BLE001 - an old suites.py that does not import here
            return None
        finally:
            os.chdir(cwd)


def changed_suites(base, now):
    """Suites whose built steps differ from base (new suites included); None if base could not be built."""
    old = suites_at(base)
    if old is None:
        return None
    return sorted(n for n in now if n not in old or _steps_key(old[n]) != _steps_key(now[n]))


def select(files, suites, base=None, step_changes=()):
    """(selected {suite: [reasons]}, notes). files: changed paths; suites: the current SUITES names."""
    picked, notes = {}, []
    all_names = [n for n in suites if n not in MANUAL]
    known = set(all_names)
    mapped = {s for v in AREA_SUITES.values() for s in v} | set(SMOKE) | set(SAFETY)

    def add(names, why):
        for n in names:
            if n in known:
                picked.setdefault(n, []).append(why)

    areas = {}
    for f in files:
        a = areas_of(f)
        if a is None:
            areas.setdefault('ALL', []).append(f'{f} is in no rule of pick.FILE_AREAS')
            continue
        if a == ['CONFIG']:
            got, cn = config_areas(base) if base else ({'ALL'}, ['config.lua changed (no base): every area'])
            notes += cn
            for x in got:
                areas.setdefault(x, []).append(f)
            continue
        for x in a:
            areas.setdefault(x, []).append(f)
    mod_changed = any(f.startswith(('mod/', 'mod_dev/')) and areas_of(f) != [] for f in files)
    if 'ALL' in areas:
        add(all_names, areas['ALL'][0] + ': every suite')
    for area, fs in areas.items():
        if area == 'ALL':
            continue
        add(AREA_SUITES.get(area, []), f'{area}: {fs[0]}' + (f' (+{len(fs) - 1})' if len(fs) > 1 else ''))
    if mod_changed:
        add(SMOKE, 'any mod change')
        # a suite in no area cannot be judged: it runs on every mod change
        add([n for n in all_names if n not in mapped], 'suite in no area of pick.AREA_SUITES')
    if SAFETY_AREAS & set(areas) or 'ALL' in areas:
        add(SAFETY, 'hard rule: the player never touches a model car')
        missing = [n for n in SAFETY if n not in known]
        if missing:
            notes.append('safety suites not in suites.py yet (PR #32): ' + ', '.join(missing))
    add(step_changes, 'its steps changed (suites.py / probe files)')
    return picked, notes


def release(suites):
    return [n for n in suites if n not in MANUAL]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--since', metavar='REF', help='compare with this ref (default: merge base with origin/main)')
    ap.add_argument('--release', action='store_true', help='every suite (a version release)')
    ap.add_argument('--why', action='store_true', help='the reasons each suite was picked')
    ap.add_argument('--names', action='store_true', help='only the comma-separated suite list (for run.py --suite)')
    a = ap.parse_args(argv)
    sys.path.insert(0, os.path.dirname(HERE))
    from harness.suites import SUITES
    if a.release:
        names = release(SUITES)
        print(','.join(names) if a.names else f'release: all {len(names)} suites\n' + ','.join(names))
        return names
    base = base_ref(a.since)
    files = changed_files(base)
    steps = changed_suites(base, SUITES)
    notes = []
    if steps is None:
        notes.append(f'suites.py at {base[:10]} could not be built: every suite whose file changed is not known')
        if any(f.startswith('tools/harness/') and f.endswith(('.lua', 'suites.py')) for f in files):
            steps = [n for n in SUITES if n not in MANUAL]
        else:
            steps = []
    picked, n2 = select(files, SUITES, base, steps)
    notes += n2
    names = [n for n in SUITES if n in picked]
    if a.names:
        print(','.join(names))
        return names
    print(f'{len(files)} changed file(s) since {base[:10]}; {len(names)} of {len(release(SUITES))} suites')
    for n in notes:
        print('  note: ' + n)
    for n in names:
        print(f'  {n}' + (('  <- ' + '; '.join(picked[n][:3])) if a.why else ''))
    if names:
        print('\npython tools/harness/run.py --asked --suite ' + ','.join(names))
    return names


if __name__ == '__main__':
    main()
