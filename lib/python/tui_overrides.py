"""Per-app tuning: ``<config>/overrides.tsv`` (lib/python/mu_paths.py).

While that file does not exist yet, the old ``<state>/user_overrides.tsv`` is
read; the first save writes the new file (the old one is left as it was, the
engine then reads the new one). MAC_UPDATE_OVERRIDES_FILE wins for both.
Line format: group<TAB>id<TAB>mode<TAB>source. Missing apps are automatic.
The file is read leniently (bad lines are kept aside, never fatal) and
written atomically.
"""
import os

from tui_settings import atomic_write, read_private

GROUPS = ('appstore', 'cli', 'brew', 'cask', 'internet', 'system')
MODES = ('auto', 'manual', 'skip')
SOURCES = ('', 'brew', 'appstore', 'vendor', 'native')
FILENAME = 'user_overrides.tsv'          # old location, in the state folder
CONFIG_FILENAME = 'overrides.tsv'        # current location, in the config folder
HEADER = '# group\tid\tmode\tsource — written by the macOS Updates terminal interface\n'


def state_dir(explicit=None):
    if explicit:
        return explicit
    import mu_paths
    try:
        return mu_paths.state_dir()
    except mu_paths.PathError:
        return os.path.join(os.path.expanduser('~/.local/state'), 'mac-update')


def _valid(group, ident, mode, source):
    return (group in GROUPS and ident and '\t' not in ident and '\n' not in ident and len(ident) <= 512
            and mode in MODES and source in SOURCES)


def config_dir(explicit=None):
    if explicit:
        return explicit
    import mu_paths
    try:
        return mu_paths.config_dir()
    except mu_paths.PathError:
        return os.path.join(os.path.expanduser('~/.config'), 'mac-update')


class OverrideStore:
    def __init__(self, directory=None, config=None):
        override = os.environ.get('MAC_UPDATE_OVERRIDES_FILE')
        self.path = override or os.path.join(config_dir(config), CONFIG_FILENAME)
        self.legacy_path = None if override else os.path.join(state_dir(directory), FILENAME)
        self.rows = {}        # (group, id) -> (mode, source)
        self.comments = []    # the user's own comment lines, kept on save
        self.load()

    @property
    def read_path(self):
        if self.legacy_path and not os.path.lexists(self.path) and os.path.isfile(self.legacy_path):
            return self.legacy_path
        return self.path

    def load(self):
        self.rows = {}
        self.comments = []
        self.error = None
        try:
            data = read_private(self.read_path, 4 * 1024 * 1024, strict=False)
        except OSError as exc:
            self.error = str(exc)
            return
        if data is None:
            return
        lines = data.decode('utf-8', 'replace').splitlines()
        seen = set()
        for line in lines:
            if line.lstrip().startswith('#'):
                if line.strip() != HEADER.strip():
                    self.comments.append(line.rstrip('\r'))
                continue
            if not line.strip():
                continue
            parts = line.split('\t')
            parts += [''] * (4 - len(parts))
            group, ident, mode, source = (p.strip() for p in parts[:4])
            # Read what lib/overrides.sh reads: any letter case, an unknown
            # source ignored, and the first of two rows for one id.
            group, mode, source = group.lower(), mode.lower(), source.lower()
            if source not in SOURCES:
                source = ''
            key = (group, ident.casefold())
            if key not in seen and _valid(group, ident, mode, source):
                seen.add(key)
                self.rows[(group, ident)] = (mode, source)

    def _find_exact(self, group, ident):
        target = (str(group).casefold(), str(ident).casefold())
        for (g, i), val in self.rows.items():
            if (str(g).casefold(), str(i).casefold()) == target:
                return val
        return None

    def get(self, group, ident, default='auto', aliases=()):
        """(mode, source); matches case-insensitively, then exact alias pairs,
        then group wildcard '*'; ``default`` applies when no line exists."""
        found = self._find_exact(group, ident)
        if found is not None:
            return found
        for ag, ai in aliases or ():
            if ag and ai:
                found = self._find_exact(ag, ai)
                if found is not None:
                    return found
        found = self._find_exact(group, '*')
        if found is not None:
            return found
        return (default if default in MODES else 'auto', '')

    def set_many(self, keys, mode=None, source=None, defaults=None, aliases_map=None):
        defaults = defaults or {}
        aliases_map = aliases_map or {}
        for group, ident in keys:
            aliases = aliases_map.get((group, ident), ())
            default = defaults.get((group, ident), 'auto')
            old_mode, old_source = self.get(group, ident, default, aliases=aliases)
            new = (mode if mode is not None else old_mode, source if source is not None else old_source)
            if not _valid(group, ident, new[0], new[1]):
                raise ValueError('invalid_override')
            drop_targets = {(str(group).casefold(), str(ident).casefold())}
            for ag, ai in aliases or ():
                if ag and ai:
                    drop_targets.add((str(ag).casefold(), str(ai).casefold()))
            for existing in [k for k in self.rows if (str(k[0]).casefold(), str(k[1]).casefold()) in drop_targets]:
                self.rows.pop(existing, None)
            # No line for the default (a non-auto default is the inventory's
            # suggestion, so a later MAC_UPDATE_NEW_APP_MODE change applies),
            # unless a "*" row would then decide differently.
            if new == (default, '') and self.get(group, ident, default, aliases=aliases) == new:
                continue
            self.rows[(group, ident)] = new
        self.save()

    def save(self):
        body = HEADER + ''.join(c + '\n' for c in self.comments) + ''.join('%s\t%s\t%s\t%s\n' % (g, i, m, s) for (g, i), (m, s) in sorted(self.rows.items()))
        directory = os.path.dirname(self.path)
        if not os.path.isdir(directory):
            import mu_paths
            mu_paths.make_private_dirs(directory)
        atomic_write(self.path, body.encode('utf-8'), mode=0o600, private_root=True)

    def export_rows(self):
        return [[g, i, m, s] for (g, i), (m, s) in sorted(self.rows.items())]

    def import_rows(self, rows):
        imported = {}
        valid = [row for row in rows
                 if isinstance(row, list) and len(row) == 4 and all(isinstance(x, str) for x in row) and _valid(*row)]
        wildcards = {row[0] for row in valid if row[1] == '*'}
        for row in valid:
            # An explicit "auto" only matters next to a "*" row of its group.
            if (row[2], row[3]) != ('auto', '') or (row[1] != '*' and row[0] in wildcards):
                imported[(row[0], row[1])] = (row[2], row[3])
        self.rows = imported
        self.save()
        return len(imported)
