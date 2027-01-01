"""Read-only app lists for the Apps and Catalog screens.

The Apps list comes from the saved inventory snapshot when present, else from
APPLICATIONS.md. Neither path scans the Mac or changes any state; "Scan now"
runs build_inventory.sh as a separate, explicit job.
"""
import os
import re

KIND_ORDER = ('appstore', 'cask', 'internet', 'brew', 'cli', 'system')
METHOD_ORIGINS = ('tested', 'detected', 'manual')


MODES = ('auto', 'manual', 'skip')


def _row(group, ident, name, version='', path='', method='', origin='', confidence='', default_mode='auto'):
    return dict(group=group, id=str(ident)[:300], name=str(name or ident)[:200], version=str(version or '')[:40],
                path=str(path or '')[:400], method=str(method or '')[:40],
                method_origin=origin if origin in METHOD_ORIGINS else '',
                confidence=confidence if confidence in ('high', 'medium', 'low') else '',
                default_mode=default_mode if default_mode in MODES else 'auto')


def _evidence(record, kind):
    for item in record.get('evidence', []):
        if isinstance(item, dict) and item.get('kind') == kind:
            return item
    return None


# Mirrors lib/internet_apps.sh::internet_cask_name_for_app (tested for parity).
_CASK_TOKEN_MAP = {
    'Brave Browser': 'brave-browser',
    'Claude': 'claude',
    'Comet': 'comet',
    'Perplexity': 'perplexity',
    'Antigravity': 'antigravity',
    'Antigravity IDE': 'antigravity-ide',
    'LM Studio': 'lm-studio',
    'Cursor': 'cursor',
    'Obsidian': 'obsidian',
    'ProtonVPN': 'protonvpn',
    'Proton Mail': 'proton-mail',
    'zoom.us': 'zoom',
    'MEGAsync': 'megasync',
    'Proton Drive': 'proton-drive',
    'Warp': 'warp',
    'AppCleaner': 'appcleaner',
    'Spotify': 'spotify',
    'CapCut': 'capcut',
    'Inkscape': 'inkscape',
    'iTerm': 'iterm2',
}


def cask_token_for_app(app_name):
    if app_name in _CASK_TOKEN_MAP:
        return _CASK_TOKEN_MAP[app_name]
    lowered = ''.join('-' if ch == ' ' else ch for ch in str(app_name).lower())
    return re.sub(r'[^a-z0-9-]', '', lowered)


def _load_non_brew_internet_apps(repo):
    if not repo:
        return []
    path = os.path.join(repo, 'config', 'internet_app_methods.txt')
    if not os.path.isfile(path):
        return []
    entries = []
    try:
        with open(path, encoding='utf-8', errors='replace') as handle:
            for raw in handle:
                line = raw.split('#', 1)[0].strip()
                if not line:
                    continue
                parts = [p.strip() for p in line.split('|')]
                if len(parts) < 2:
                    continue
                app_name, method = parts[0], parts[1]
                if method not in ('brew_cask', 'appstore_gui'):
                    entries.append((app_name, cask_token_for_app(app_name)))
    except OSError:
        return []
    return entries


def _delegated_cask_info(snapshot, repo):
    """Return (delegated_cask_tokens_lower, aliases_by_instance_id).

    For installed apps in config/internet_app_methods.txt whose method is not
    brew_cask/appstore_gui, residual Homebrew packages are always hidden on the
    Apps screen (even when source=brew is set) so the row stays stable with its
    real /Applications version and never splits across cask/brew/internet.
    """
    entries = _load_non_brew_internet_apps(repo)
    if not entries:
        return set(), {}
    from inventory import APP_ALIASES, norm_name
    present_by_key = {}
    for inst in snapshot.get('instances', []):
        if inst.get('presence') != 'present' or inst.get('parent_instance_id') or inst.get('hidden'):
            continue
        path = str(inst.get('path') or '')
        for val in (inst.get('name'), os.path.basename(path)[:-4] if path.endswith('.app') else ''):
            if val:
                present_by_key.setdefault(norm_name(str(val)), inst)
    delegated = set()
    aliases_by_inst = {}
    for app_name, tok in entries:
        if not tok:
            continue
        keys = [norm_name(app_name)]
        for alias in APP_ALIASES.get(app_name, ()):
            keys.append(norm_name(alias))
        inst = next((present_by_key[k] for k in keys if k in present_by_key), None)
        if inst is None:
            continue
        delegated.add(tok.casefold())
        # Same order as the engine: exact internet names, then cask/brew tokens.
        alias_pairs = [('internet', app_name), ('cask', tok), ('brew', tok)]
        if app_name == 'Grok Build':
            alias_pairs.insert(1, ('internet', 'Cursor'))
            alias_pairs.extend([('cask', 'cursor'), ('brew', 'cursor')])
        iid = inst.get('instance_id')
        if iid:
            aliases_by_inst[iid] = tuple(alias_pairs)
    return delegated, aliases_by_inst


def apps_from_snapshot(snapshot, repo=None, overrides=None):
    rows, covered = [], set()
    del overrides  # kept for backward compatibility; rows no longer flip on source=brew
    delegated, aliases_by_inst = _delegated_cask_info(snapshot, repo) if repo is not None else (set(), {})
    for package in snapshot.get('packages', []):
        if package.get('presence') != 'present':
            continue
        manager = str(package.get('manager', ''))
        evidence = _evidence(package, 'homebrew') or _evidence(package, 'npm') or {}
        token = str(evidence.get('token') or package.get('name') or '')
        if (manager == 'homebrew' and token.casefold() in delegated
                and not str(package.get('source_identity') or '').startswith('formula:')):
            # Residual Caskroom receipt for an app managed natively/by vendor feed.
            continue
        name = package.get('name') or evidence.get('token') or evidence.get('name') or package.get('source_identity') or '?'
        related = [r for r in package.get('related_instance_ids', []) if isinstance(r, str)]
        group = 'cli' if manager == 'npm' else ('cask' if manager == 'homebrew' and related else
                                              ('brew' if manager == 'homebrew' else 'cli'))
        if group == 'cask':
            covered.update(related)
        rows.append(_row(group, name, name, package.get('version'), package.get('prefix'),
                         package.get('method'), package.get('method_origin'), package.get('confidence')))
    for inst in snapshot.get('instances', []):
        if inst.get('presence') != 'present' or inst.get('instance_id') in covered or inst.get('parent_instance_id'):
            continue
        if inst.get('hidden'):
            # Helpers, background agents and browser-hosted apps: app_detect
            # marks them hidden; they are neither listed nor counted.
            continue
        bundle = inst.get('bundle_id') or ''
        path = inst.get('path') or ''
        stem = os.path.basename(path.rstrip('/'))
        stem = stem[:-4] if stem.endswith('.app') else stem
        label = inst.get('name') or stem or '?'
        ipad = _evidence(inst, 'app_store_ipad')
        store = _evidence(inst, 'mas') or _evidence(inst, 'app_store_receipt') or ipad
        # A wrapped iPad app saved before its metadata was read: no evidence yet.
        unread = not bundle and not inst.get('name') and inst.get('method') == 'appstore'
        if store or unread:
            group, ident = 'appstore', (store or {}).get('store_id') or bundle or label
        elif path.startswith('/System/') or bundle.startswith('com.apple.'):
            group, ident = 'system', bundle or label
        else:
            group, ident = 'internet', bundle or label
        row = _row(group, ident, label, inst.get('short_version'),
                   path, inst.get('method'), inst.get('method_origin'), inst.get('confidence'),
                   inst.get('default_mode', 'auto'))
        aliases = aliases_by_inst.get(inst.get('instance_id'))
        if group == 'internet' and aliases:
            row['override_aliases'] = aliases
        elif ipad or unread:
            # The App Store step also accepts the store name and the file name.
            names = [(ipad or {}).get('name'), stem]
            row['override_aliases'] = tuple(('appstore', str(v)) for v in names if v)
        rows.append(row)
    return rows


_MD_GROUPS = {'1': 'system', '2': 'appstore', '3': 'internet', '4': 'brew'}


def _apps_from_schema1(text):
    """APPLICATIONS.md as written by inventory_render (headings are localized)."""
    from inventory_render import _KEYS, _LABELS
    apps_titles = {labels[_KEYS.index('apps')] for labels in _LABELS.values()}
    package_titles = {labels[_KEYS.index('packages')] for labels in _LABELS.values()}
    rows, section, table_line = [], None, 0
    for line in text.splitlines():
        if line.startswith('## '):
            title = line[3:].strip()
            if title in apps_titles and not section:
                section, table_line = 'apps', 0
            elif title in package_titles and section == 'apps':
                section, table_line = 'packages', 0
            elif section:
                break   # preserved notes follow: never current membership
            continue
        if not section or not line.startswith('|'):
            continue
        table_line += 1
        if table_line <= 2:     # header and separator
            continue
        cells = [c.strip().replace('\\|', '|') for c in re.split(r'(?<!\\)\|', line.strip()[1:-1])]
        cells = ['' if c == '?' else c for c in cells]
        if section == 'apps' and len(cells) >= 7:
            name, version, path, source = cells[0], cells[1], cells[2], cells[5]
            stem = os.path.basename(path)
            name = name or (stem[:-4] if stem.endswith('.app') else stem)
            group = ('appstore' if source == 'app_store' else
                     'system' if path.startswith('/System/') else 'internet')
            if name:
                rows.append(_row(group, name, name, version, path))
        elif section == 'packages' and len(cells) >= 8:
            identity, manager, version, prefix = cells[:4]
            kind, _, token = identity.partition(':')
            if kind not in ('formula', 'cask') or not token:
                token = identity
            group = ('cask' if kind == 'cask' else 'brew') if manager == 'homebrew' else 'cli'
            if token:
                rows.append(_row(group, token, token, version, prefix))
    return rows


def apps_from_markdown(text):
    if '<!-- local-inventory schema=1 ' in text:
        return _apps_from_schema1(text)
    rows, group, sub = [], None, ''
    for line in text.splitlines():
        heading = re.match(r'^##\s+\S+\s+(\d)\b', line)
        if heading:
            group, sub = _MD_GROUPS.get(heading.group(1)), ''
            continue
        if line.startswith('## '):
            group = None
            continue
        if line.startswith('### '):
            sub = line.lower()
            continue
        if not group or not line.startswith('|') or re.match(r'^\|\s*-', line):
            continue
        cells = [c.strip() for c in line.strip().strip('|').split('|')]
        if len(cells) < 2 or cells[0] in ('Nazwa', 'Pakiet', 'Name', 'Package', ''):
            continue
        name = re.sub(r'\s*[\U0001F100-\U0001FAFF☀-➿]+\s*', ' ', cells[0]).strip()
        kind = group
        if group == 'brew':
            kind = 'cask' if 'cask' in sub else ('cli' if 'npm' in sub or 'cli' in sub else 'brew')
        version = cells[1] if kind != 'appstore' and re.match(r'^[0-9][\w.\-+]*$', cells[1]) else ''
        ident = cells[1] if kind == 'appstore' and cells[1].isdigit() else name
        rows.append(_row(kind, ident, name, version))
    return rows


def load_apps(repo, state_dir=None, overrides=None):
    """Return dict(rows=[...], source='snapshot'|'markdown'|None, error=str|None)."""
    try:
        from inventory_store import load_snapshot
        snapshot = load_snapshot(state_dir)
    except Exception as exc:   # invalid or unsafe store: fall back, never crash
        snapshot, error = None, str(exc)[:200]
    else:
        error = None
    if snapshot:
        if overrides is None:
            try:
                from tui_overrides import OverrideStore
                overrides = OverrideStore(directory=state_dir).rows
            except Exception:
                overrides = {}
        rows = apps_from_snapshot(snapshot, repo=repo, overrides=overrides)
        if rows:
            return dict(rows=_sorted(rows), source='snapshot', error=None)
    import mu_paths
    path = mu_paths.report_path('APPLICATIONS.md', root=repo, read=True)
    try:
        if os.path.isfile(path) and not os.path.islink(path):
            with open(path, encoding='utf-8', errors='replace') as handle:
                rows = apps_from_markdown(handle.read(4 * 1024 * 1024))
            if rows:
                return dict(rows=_sorted(rows), source='markdown', error=error)
    except OSError as exc:
        error = str(exc)[:200]
    return dict(rows=[], source=None, error=error)


def _sorted(rows):
    seen, out = set(), []
    for row in sorted(rows, key=lambda r: (KIND_ORDER.index(r['group']), r['name'].casefold())):
        key = (row['group'], row['id'])
        if key not in seen:
            seen.add(key)
            out.append(row)
    return out


def load_catalog(repo, state_dir=None):
    """Read catalog metadata and this Mac's saved snapshot, without a host scan."""
    from inventory_store import load_snapshot
    from setup_catalog import build_catalog_view, load_setup_catalog
    recipes = load_setup_catalog(repo)
    snapshot = load_snapshot(state_dir)
    view = build_catalog_view(snapshot or {}, recipes, [], {})
    return dict(view, snapshot=snapshot, recipes=recipes)


def _installed_by_name(snapshot):
    """Apps present on this Mac, keyed by normalized name, bundle file name and
    bundle id (instance names, hidden ones included), from the saved snapshot."""
    import unicodedata
    found = {}
    for inst in (snapshot or {}).get('instances', []) or []:
        if not isinstance(inst, dict) or inst.get('presence') not in (None, 'present'):
            continue
        path = str(inst.get('path') or '')
        for value in (inst.get('name'), os.path.basename(path)[:-4] if path.endswith('.app') else '', inst.get('bundle_id')):
            if value:
                found.setdefault(unicodedata.normalize('NFC', str(value)).casefold().strip(), inst)
    return found


def _first_text(targets, *fields):
    for target in targets:
        if isinstance(target, dict):
            for field in fields:
                if target.get(field):
                    return str(target[field])[:40]
    return ''


def catalog_rows(model):
    """Every tested app of the catalog, with this Mac's saved install state.

    Installable rows come first, installed ones after, each group by name.
    "Installed" also covers an app the detector found under the product's name
    or bundle id, whatever its update method. Nothing is scanned here: version
    and update method come from the saved snapshot only, and an app whose state
    is unknown stays installable."""
    import unicodedata
    rows = []
    present = _installed_by_name((model or {}).get('snapshot'))
    for row in (model or {}).get('rows', []):
        targets = [t for t in row.get('installed') or [] if isinstance(t, dict)]
        installed = row.get('installation_status') == 'already_installed' or bool(targets)
        if not installed:
            keys = {unicodedata.normalize('NFC', str(v)).casefold().strip()
                    for v in (row.get('name'), row.get('product_id'), row.get('bundle_id')) if v}
            match = next((present[k] for k in sorted(keys) if k in present), None)
            if match is not None:
                installed, targets = True, [match]
        sources = [s.get('source_id') for s in row.get('sources', []) if isinstance(s, dict) and s.get('source_id')]
        rows.append(dict(product_id=row['product_id'], name=row.get('name', row['product_id']), sources=sources,
                         recommended=row.get('recommended_source_id') or (sources[0] if sources else None),
                         status=row.get('installation_status', 'manual'), installed=installed,
                         version=_first_text(targets, 'short_version', 'version') if installed else '',
                         method=_first_text(targets, 'method') if installed else ''))
    rows.sort(key=lambda r: (r['installed'], r['name'].casefold()))
    return rows


def missing_catalog_rows(model):
    """Tested apps that are not installed (the installable part of catalog_rows)."""
    return [r for r in catalog_rows(model) if not r['installed']]


def prepare_catalog_selection(model, selected, sources):
    """Only explicit product/source pairs enter the existing installation plan."""
    from policy_runtime import utc_now
    from setup_catalog import _save_install_plan, prepare_catalog_selections
    if not selected:
        raise ValueError('catalog_selection_empty')
    if not model.get('snapshot'):
        raise ValueError('inventory_missing')
    if any(product not in sources for product in selected):
        raise ValueError('catalog_source_required')
    plan = prepare_catalog_selections([(product, sources[product]) for product in sorted(selected)],
                                      model['snapshot'], model['recipes'], utc_now())
    return _save_install_plan(plan)
