"""Per-app / per-group emoji from config/app_glyphs.tsv (the only place they are defined).

``glyph_for(name)`` returns the emoji or '' (missing name, missing file). The
glyph is only ever a display prefix: it is never part of a name or a matching key.
"""

import os
import re

_CACHE = {}
_INDEX = {}

# Alternative names (cask token, CLI command, short name) -> the config/app_glyphs.tsv key.
ALIASES = {
    'zoom': 'zoom.us', 'chrome': 'Google Chrome', 'firefox@developer-edition': 'Firefox Developer Edition',
    'firefox-developer-edition': 'Firefox Developer Edition', 'iterm2': 'iTerm', 'docker': 'Docker Desktop',
    'docker-desktop': 'Docker Desktop', 'vscode': 'Visual Studio Code', 'code': 'Visual Studio Code',
    'codex': 'ChatGPT / Codex', 'chatgpt': 'ChatGPT / Codex', 'megasync': 'MEGAsync', 'mega': 'MEGAsync',
    'protonmail': 'Proton Mail', 'proton-mail': 'Proton Mail', 'lm-studio': 'LM Studio', 'ledger-live': 'Ledger Live',
    'claude-code': 'claude-code', 'opencode': 'OpenCode', 'agy': 'agy-cli', 'cursor-agent': 'cursor-agent',
}
# Fallback per source (kind of row) -> group name in the same table.
SOURCE_GROUPS = {
    'brew': 'Homebrew', 'cask': 'Homebrew', 'mas': 'App Store', 'appstore': 'App Store',
    'direct': 'Internet apps', 'internet': 'Internet apps', 'cli': 'Native CLI & npm', 'system': 'macOS',
}


def _path():
    override = os.environ.get('MAC_UPDATE_APP_GLYPHS')
    if override:
        return override
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'config', 'app_glyphs.tsv')


def load_glyphs(path=None):
    path = path or _path()
    if path not in _CACHE:
        table = {}
        try:
            with open(path, encoding='utf-8') as stream:
                for line in stream:
                    if not line.strip() or line.startswith('#'):
                        continue
                    name, _, glyph = line.rstrip('\n').partition('\t')
                    if name and glyph.strip():
                        table[name.strip()] = glyph.strip().split()[0]
        except OSError:
            pass
        _CACHE[path] = table
    return _CACHE[path]


def glyph_for(name):
    return load_glyphs().get(str(name), '')


def _norm(name):
    name = str(name or '').strip().casefold()
    if name.endswith('.app'):
        name = name[:-4]
    return re.sub(r'[^a-z0-9]+', '', name)


def app_emoji(name, row=None):
    """Emoji for a display name, bundle name (``Foo.app``), cask token or CLI command; case- and
    punctuation-insensitive. Unknown names fall back to the glyph of their source (row['group'] or
    row['source']: brew/cask/mas/appstore/direct/internet/cli/system); '' when there is no hint at all."""
    table = load_glyphs()
    key = id(table)
    index = _INDEX.get(key)
    if index is None:
        index = _INDEX[key] = {_norm(k): v for k, v in table.items()}
    raw = str(name or '').strip()
    candidates = [raw, raw[:-4] if raw.casefold().endswith('.app') else raw]
    if row:
        candidates += [row.get('id'), row.get('name')]
    for cand in candidates:
        cand = str(cand or '').strip()
        if not cand:
            continue
        if cand in table:
            return table[cand]
        alias = ALIASES.get(cand.casefold())
        if alias and alias in table:
            return table[alias]
        hit = index.get(_norm(cand))
        if hit:
            return hit
    source = (row or {}).get('group') or (row or {}).get('source')
    return table.get(SOURCE_GROUPS.get(str(source), ''), '')
