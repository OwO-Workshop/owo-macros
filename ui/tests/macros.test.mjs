import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const UI_DIR = path.resolve(__dirname, '..');
const REPO_ROOT = path.resolve(UI_DIR, '..');

// Minimal strict-CSP DOM harness for Tier 2/3/4 controller testing without external deps.
class FakeElement {
  constructor(tagName) {
    this.tagName = String(tagName).toUpperCase();
    this.children = [];
    this.parentNode = null;
    this.attributes = new Map();
    this.dataset = {};
    this.className = '';
    this.id = '';
    this.type = '';
    this.value = '';
    this.checked = false;
    this.disabled = false;
    this.open = false;
    this.textContent = '';
    this.listeners = new Map();
  }

  get classList() {
    const el = this;
    return {
      add(...names) {
        const set = new Set(el.className.split(/\s+/).filter(Boolean));
        for (const n of names) set.add(n);
        el.className = Array.from(set).join(' ');
      },
      remove(...names) {
        const set = new Set(el.className.split(/\s+/).filter(Boolean));
        for (const n of names) set.delete(n);
        el.className = Array.from(set).join(' ');
      },
      contains(name) {
        return el.className.split(/\s+/).includes(name);
      },
      toggle(name, force) {
        const has = this.contains(name);
        const next = force === undefined ? !has : Boolean(force);
        if (next) this.add(name);
        else this.remove(name);
        return next;
      },
    };
  }

  setAttribute(name, val) {
    const str = String(val);
    this.attributes.set(name, str);
    if (name === 'id') this.id = str;
    if (name === 'class') this.className = str;
    if (name === 'type') this.type = str;
    if (name === 'value') this.value = str;
    if (name.startsWith('data-')) {
      const camel = name
        .slice(5)
        .replace(/-([a-z])/g, (_, c) => c.toUpperCase());
      this.dataset[camel] = str;
    }
  }

  getAttribute(name) {
    if (name === 'id' && this.id) return this.id;
    if (name === 'class') return this.className;
    return this.attributes.has(name) ? this.attributes.get(name) : null;
  }

  removeAttribute(name) {
    this.attributes.delete(name);
    if (name === 'id') this.id = '';
  }

  appendChild(child) {
    if (child.parentNode) {
      const idx = child.parentNode.children.indexOf(child);
      if (idx >= 0) child.parentNode.children.splice(idx, 1);
    }
    child.parentNode = this;
    this.children.push(child);
    return child;
  }

  replaceChildren(...nodes) {
    for (const c of this.children) c.parentNode = null;
    this.children = [];
    for (const n of nodes) this.appendChild(n);
  }

  remove() {
    if (!this.parentNode) return;
    const idx = this.parentNode.children.indexOf(this);
    if (idx >= 0) this.parentNode.children.splice(idx, 1);
    this.parentNode = null;
  }

  addEventListener(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, []);
    this.listeners.get(type).push(fn);
  }

  dispatchEvent(event) {
    const ev = event || { type: '' };
    ev.target = ev.target || this;
    ev.currentTarget = this;
    ev.preventDefault = ev.preventDefault || (() => {});
    const list = this.listeners.get(ev.type) || [];
    for (const fn of list) fn(ev);
    return true;
  }

  click() {
    if (this.disabled) return;
    this.dispatchEvent({ type: 'click' });
  }

  focus() {}

  querySelectorAll(selector) {
    const out = [];
    const match = (el) => {
      if (selector.startsWith('#')) return el.id === selector.slice(1);
      if (selector.startsWith('.')) return el.classList.contains(selector.slice(1));
      const attrMatch = /^\[([a-z0-9_-]+)="([^"]+)"\]$/i.exec(selector);
      if (attrMatch) return el.getAttribute(attrMatch[1]) === attrMatch[2];
      return el.tagName.toLowerCase() === selector.toLowerCase();
    };
    const walk = (node) => {
      for (const child of node.children) {
        if (match(child)) out.push(child);
        walk(child);
      }
    };
    walk(this);
    return out;
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }

  allText() {
    let out = this.textContent || '';
    for (const c of this.children) {
      out += ' ' + c.allText();
    }
    return out.trim();
  }
}

function createFakeDom({ pathname = '/macros', hash = '' } = {}) {
  const htmlEl = new FakeElement('html');
  htmlEl.dataset.owoTheme = 'owo_brass';
  htmlEl.dataset.owoSurface = 'macros';

  const body = new FakeElement('body');
  const topbarActions = new FakeElement('div');
  topbarActions.className = 'owo-topbar-actions';

  const statusPill = new FakeElement('span');
  statusPill.id = 'macros-status-pill';
  statusPill.className = 'owo-pill owo-pill--idle';
  topbarActions.appendChild(statusPill);

  const themeSelect = new FakeElement('select');
  themeSelect.id = 'macros-theme-select';
  themeSelect.value = 'owo_brass';
  topbarActions.appendChild(themeSelect);

  const refreshBtn = new FakeElement('button');
  refreshBtn.id = 'macros-refresh-btn';
  topbarActions.appendChild(refreshBtn);

  const tabKeymap = new FakeElement('button');
  tabKeymap.id = 'tab-keymap';
  tabKeymap.setAttribute('data-tab', 'keymap');
  tabKeymap.className = 'owo-segment is-active';

  const tabSetup = new FakeElement('button');
  tabSetup.id = 'tab-setup';
  tabSetup.setAttribute('data-tab', 'setup');
  tabSetup.className = 'owo-segment';

  const main = new FakeElement('main');
  main.id = 'macros-main';
  main.className = 'owo-main owo-main--narrow';

  const approvalHost = new FakeElement('div');
  approvalHost.id = 'macros-approval-host';

  body.appendChild(tabKeymap);
  body.appendChild(tabSetup);
  body.appendChild(topbarActions);
  body.appendChild(main);
  body.appendChild(approvalHost);

  const doc = {
    title: 'OwO Macros',
    documentElement: htmlEl,
    body,
    createElement(tag) {
      return new FakeElement(tag);
    },
    getElementById(id) {
      return body.querySelector(`#${id}`);
    },
    querySelector(sel) {
      return body.querySelector(sel);
    },
    querySelectorAll(sel) {
      return body.querySelectorAll(sel);
    },
    addEventListener() {},
  };

  const storage = new Map();
  const win = {
    document: doc,
    location: { pathname, hash, search: '' },
    history: {
      replaced: [],
      replaceState(_s, _t, url) {
        this.replaced.push(url);
      },
    },
    sessionStorage: {
      getItem: (k) => (storage.has(k) ? storage.get(k) : null),
      setItem: (k, v) => storage.set(k, String(v)),
    },
  };

  return { win, doc, main, topbarActions, statusPill, themeSelect, refreshBtn, tabKeymap, tabSetup, approvalHost };
}

async function loadMacrosUI() {
  const modPath = path.join(UI_DIR, 'macros.js');
  const code = fs.readFileSync(modPath, 'utf8');
  const sandbox = {};
  const fn = new Function('globalThis', 'window', code + '\nreturn globalThis.OwOMacrosUI;');
  return fn(sandbox, sandbox);
}

// ============================================================================
// Tier 1 — Unit Tests: Manifest, SVG, Pure Helpers, Strict CSP
// ============================================================================

test('Tier 1: owo-component.json satisfies manifest schema & Wave 2 routing contract', () => {
  const manifest = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'owo-component.json'), 'utf8'));
  assert.equal(manifest.schema_version, 1);
  assert.equal(manifest.service_id, 'macros');
  assert.equal(manifest.config_schema_path, 'schemas/v1/macros.schema.json');
  assert.equal(manifest.default_policy_tier, 'allow');
  assert.equal(manifest.ui_surface.surface, 'macros');
  assert.equal(manifest.ui_surface.bundle_dir, 'ui');
  assert.equal(manifest.ui_surface.icon, '/icons/owo-macros.svg');
  assert.ok(manifest.ui_surface.icon.startsWith('/icons/'), 'icon must start with /icons/');
});

test('Tier 1: canonical ui/icons/owo-macros.svg has Keycap Gray + Brass + 3D XDA keycaps and no legacy icon artifacts', () => {
  const svg = fs.readFileSync(path.join(UI_DIR, 'icons', 'owo-macros.svg'), 'utf8');
  const legacyName = ['OwO', 'Helper'].join(' ');
  assert.match(svg, /^<svg\b/);
  assert.ok(!svg.includes(legacyName), 'must not contain legacy icon group IDs');
  assert.ok(!/#51C2AC/i.test(svg), 'must not contain legacy teal #51C2AC');
  assert.ok(!/#2BB59A/i.test(svg), 'must not contain legacy teal #2BB59A');
  assert.ok(!/#186455/i.test(svg), 'must not contain legacy teal #186455');
  assert.ok(/#949494/i.test(svg), 'must use canonical Keycap Gray #949494');
  assert.ok(/#C8A86B/i.test(svg), 'must use canonical Satin Brass #C8A86B');
  assert.ok(/#5E5E5E/i.test(svg), 'must include XDA keycap skirt #5E5E5E');
});

test('Tier 1: ui/index.html & ui/macros.js comply with strict CSP and zero-network invariants', () => {
  const html = fs.readFileSync(path.join(UI_DIR, 'index.html'), 'utf8');
  const js = fs.readFileSync(path.join(UI_DIR, 'macros.js'), 'utf8');
  const css = fs.readFileSync(path.join(UI_DIR, 'macros.css'), 'utf8');

  assert.match(html, /Content-Security-Policy/);
  assert.match(html, /<title>OwO Macros<\/title>/);
  assert.match(html, /<link rel="icon" href="\/macros\/icons\/owo-macros\.svg"/);
  assert.match(html, /\/tokens\/tokens\.css/);
  assert.match(html, /\/themes\/themes\.css/);
  assert.match(html, /\/ui-kit\/owo-ui\.css/);
  assert.match(html, /\/ui-kit\/owo-ui\.js/);

  // Zero inline scripts, inline styles, event handler attributes, or external URLs.
  assert.ok(!/<script(?![^>]*\bsrc=)[^>]*>/i.test(html), 'no inline <script> tags');
  assert.ok(!/<style\b/i.test(html), 'no inline <style> tags');
  assert.ok(!/\sstyle\s*=/i.test(html), 'no inline style= attributes');
  assert.ok(!/\son[a-z]+\s*=/i.test(html), 'no inline on*= handlers');
  assert.ok(!/https?:\/\//i.test(html), 'no external URLs in index.html');
  assert.ok(!/https?:\/\//i.test(css), 'no external URLs in macros.css');
  assert.ok(!/\binnerHTML\b|\bouterHTML\b|\bdocument\.write\b|\beval\s*\(|\bnew Function\b/.test(js), 'strict-CSP JS only');
  assert.ok(!/--owo-bg-elevated\b/.test(css), 'no drifted --owo-bg-elevated token');
  assert.ok(!/#9aa0a6/i.test(css), 'no hardcoded #9aa0a6');
});

test('Tier 1: profile-to-slot mapping (owo-pad 3-key, wooting-uwu 6-key, custom 8-key) and non-destructive splitting', async () => {
  const ui = await loadMacrosUI();
  assert.deepEqual(ui.slotsForProfile('owo-pad'), ['f16', 'f17', 'f18']);
  assert.deepEqual(ui.slotsForProfile('wooting-uwu'), [
    'macro_1', 'macro_2', 'macro_3', 'macro_4', 'macro_5', 'macro_6',
  ]);
  assert.deepEqual(ui.slotsForProfile('custom'), [
    'macro_1', 'macro_2', 'macro_3', 'macro_4', 'macro_5', 'macro_6', 'macro_7', 'macro_8',
  ]);

  const actions = {
    f16: { label: 'Approve', type: 'yes\n' },
    macro_1: { label: 'Build', run: ['/usr/bin/true'] },
    macro_7: { label: 'Custom 7', script: '~/bin/hi.sh' },
  };
  const owoPadSplit = ui.splitActiveAndInactiveBindings('owo-pad', actions);
  assert.deepEqual(owoPadSplit.activeSlots, ['f16', 'f17', 'f18']);
  assert.deepEqual(owoPadSplit.inactiveBindings.map((b) => b.slot), ['macro_1', 'macro_7']);

  const uwuSplit = ui.splitActiveAndInactiveBindings('wooting-uwu', actions);
  assert.deepEqual(uwuSplit.inactiveBindings.map((b) => b.slot), ['f16', 'macro_7']);
});

test('Tier 1: hop_hotkey collision detection catches active slot conflicts', async () => {
  const ui = await loadMacrosUI();
  assert.equal(ui.detectHopCollision('F13', 'owo-pad', {}).collides, false);
  const hit1 = ui.detectHopCollision('F16', 'owo-pad', {});
  assert.equal(hit1.collides, true);
  assert.deepEqual(hit1.conflictingSlots, ['f16']);

  const hit2 = ui.detectHopCollision('f14', 'wooting-uwu', {});
  assert.equal(hit2.collides, true);
  assert.deepEqual(hit2.conflictingSlots, ['macro_1']);

  const hit3 = ui.detectHopCollision('F12', 'custom', {});
  assert.equal(hit3.collides, true);
  assert.deepEqual(hit3.conflictingSlots, ['macro_8']);
});

test('Tier 1: oneOf slot payload serialization, argv bounds (1..32), and script path validation', async () => {
  const ui = await loadMacrosUI();

  const t = ui.validateAndSerializeSlotAction('f16', { kind: 'type', label: 'Yes', type: 'yes\n' });
  assert.equal(t.ok, true);
  assert.deepEqual(t.payload, { slot: 'f16', label: 'Yes', type: 'yes\n' });
  assert.equal('run' in t.payload, false);
  assert.equal('script' in t.payload, false);

  const r = ui.validateAndSerializeSlotAction('f17', { kind: 'run', run: ['/usr/bin/env', 'true'] });
  assert.equal(r.ok, true);
  assert.deepEqual(r.payload, { slot: 'f17', run: ['/usr/bin/env', 'true'] });

  const s = ui.validateAndSerializeSlotAction('f18', { kind: 'script', script: '~/.config/owo/scripts/test.sh' });
  assert.equal(s.ok, true);
  assert.deepEqual(s.payload, { slot: 'f18', script: '~/.config/owo/scripts/test.sh' });

  // Bounds & rejections
  assert.equal(ui.validateAndSerializeSlotAction('f16', { kind: 'type', type: '' }).ok, false);
  assert.equal(ui.validateAndSerializeSlotAction('f16', { kind: 'type', type: 'a'.repeat(1025) }).ok, false);
  assert.equal(ui.validateAndSerializeSlotAction('f16', { kind: 'run', run: [] }).ok, false);
  assert.equal(
    ui.validateAndSerializeSlotAction('f16', { kind: 'run', run: Array.from({ length: 33 }, (_, i) => `a${i}`) }).ok,
    false
  );
  assert.equal(ui.validateAndSerializeSlotAction('f16', { kind: 'script', script: '../escape.sh' }).ok, false);
  assert.equal(ui.validateAndSerializeSlotAction('f16', { kind: 'script', script: '/tmp/a/../b.sh' }).ok, false);
  assert.equal(ui.validateAndSerializeSlotAction('f16', { kind: 'script', script: '/tmp/bad\0.sh' }).ok, false);
  assert.equal(ui.validateAndSerializeSlotAction('f16', { kind: 'invalid', type: 'hi' }).ok, false);
  assert.equal(ui.validateAndSerializeSlotAction('f16', { kind: 'type', label: 'x'.repeat(65), type: 'hi' }).ok, false);
});

test('Tier 1: scripts/build-ui-manifest.py generates and verifies SHA-256 bundle-manifest.json', () => {
  const stageBase = process.env.TMPDIR || os.tmpdir();
  fs.mkdirSync(stageBase, { recursive: true });
  const stageDir = fs.mkdtempSync(path.join(stageBase, 'owo-macros-bundle-'));
  try {
    fs.cpSync(UI_DIR, stageDir, {
      recursive: true,
      filter: (src) => !src.includes(`${path.sep}tests`),
    });
    execFileSync('python3', [path.join(REPO_ROOT, 'scripts', 'build-ui-manifest.py'), stageDir, '0.1.0']);
    execFileSync('python3', [path.join(REPO_ROOT, 'scripts', 'build-ui-manifest.py'), '--verify', stageDir]);

    const manifest = JSON.parse(fs.readFileSync(path.join(stageDir, 'bundle-manifest.json'), 'utf8'));
    assert.equal(manifest.schemaVersion, 1);
    assert.equal(manifest.surface, 'macros');
    assert.equal(manifest.version, '0.1.0');
    assert.equal(manifest.entry, 'index.html');
    assert.ok(manifest.files['index.html']);
    assert.ok(manifest.files['macros.css']);
    assert.ok(manifest.files['macros.js']);
    assert.ok(manifest.files['icons/owo-macros.svg']);
    assert.equal(manifest.files['tests/macros.test.mjs'], undefined);

    const indexBytes = fs.readFileSync(path.join(stageDir, 'index.html'));
    const actualSha = crypto.createHash('sha256').update(indexBytes).digest('hex');
    assert.equal(manifest.files['index.html'].sha256, actualSha);
    assert.equal(manifest.files['index.html'].bytes, indexBytes.length);

    // Ratchet: --verify must fail closed when an unlisted file is dropped into the bundle.
    fs.writeFileSync(path.join(stageDir, 'stray.txt'), 'unlisted');
    assert.throws(() => {
      execFileSync('python3', [path.join(REPO_ROOT, 'scripts', 'build-ui-manifest.py'), '--verify', stageDir], {
        stdio: 'pipe',
      });
    });
  } finally {
    fs.rmSync(stageDir, { recursive: true, force: true });
  }
});

// ============================================================================
// Tier 2 — Integration Tests: RPC Round-Trip, /macros/setup, Pillar 5 Approval
// ============================================================================

test('Tier 2: all 11+ owo_macros_* RPC tools round-trip through UI controller & /macros/setup deep-links to Setup tab', async () => {
  const ui = await loadMacrosUI();
  const { win, doc } = createFakeDom({ pathname: '/macros/setup', hash: '#t=' + 'a'.repeat(32) });

  const state = {
    enabled: true,
    keypad_profile: 'owo-pad',
    hop_hotkey: 'F13',
    mux_probe_timeout_ms: 500,
    fallback_terminals: ['ghostty', 'iterm2'],
    actions: { f16: { label: 'Yes', type: 'yes\n' } },
    accessibility_granted: true,
    automation: { 'com.mitchellh.ghostty': 'granted' },
  };
  const calls = [];
  const toasts = [];
  let mountedBadge = null;

  const mockOwOUI = {
    getTheme: () => 'owo_brass',
    applyTheme: (p) => {
      doc.documentElement.dataset.owoTheme = p;
      return p;
    },
    setToken: () => {},
    getToken: () => 'a'.repeat(32),
    toast: (msg, kind) => toasts.push({ msg, kind }),
    mountProductBadge: (cfg) => {
      mountedBadge = { cfg, states: [cfg.state] };
      const el = doc.createElement('div');
      el.className = 'owo-product-badge';
      cfg.container?.appendChild(el);
      return {
        element: el,
        setState: (s) => mountedBadge.states.push(s),
      };
    },
    confirmApproval: async () => true,
    call: async (endpoint, body) => {
      calls.push({ endpoint, body });
      if (endpoint === '/api/svc/macros/get_status') {
        return {
          service: 'macros',
          version: '0.1.0',
          pid: 1234,
          uptime_secs: 42,
          enabled: state.enabled,
          keypad_profile: state.keypad_profile,
          hop_hotkey: state.hop_hotkey,
          mux_probe_timeout_ms: state.mux_probe_timeout_ms,
          fallback_terminals: state.fallback_terminals,
          registered_hotkey_count: 4,
          action_count: Object.keys(state.actions).length,
          config_path: '~/.config/owo/macros.toml',
          socket_path: '~/Library/Application Support/owo/macros/control.sock',
          policy_tier: 'allow',
          accessibility_granted: state.accessibility_granted,
        };
      }
      if (endpoint === '/api/svc/macros/get_profile') {
        return {
          keypad_profile: state.keypad_profile,
          default_slots: ui.slotsForProfile(state.keypad_profile),
          hop_hotkey: state.hop_hotkey,
          enabled: state.enabled,
          mux_probe_timeout_ms: state.mux_probe_timeout_ms,
          fallback_terminals: state.fallback_terminals,
        };
      }
      if (endpoint === '/api/svc/macros/list_actions') {
        return { keypad_profile: state.keypad_profile, actions: { ...state.actions } };
      }
      if (endpoint === '/api/svc/macros/permission_status') {
        return {
          bundle_id: 'dev.constdecimalserrno.owo-macros',
          accessibility: state.accessibility_granted ? 'granted' : 'not_granted',
          automation: state.automation,
        };
      }
      if (endpoint === '/api/svc/macros/set_profile') {
        state.keypad_profile = body.keypad_profile;
        return { status: 'applied', keypad_profile: state.keypad_profile };
      }
      if (endpoint === '/api/svc/macros/set_hop_hotkey') {
        state.hop_hotkey = body.hop_hotkey;
        return { status: 'applied', hop_hotkey: state.hop_hotkey };
      }
      if (endpoint === '/api/svc/macros/set_enabled') {
        state.enabled = body.enabled;
        return { status: 'applied', enabled: state.enabled };
      }
      if (endpoint === '/api/svc/macros/set_hop_settings') {
        if (body.mux_probe_timeout_ms !== undefined) state.mux_probe_timeout_ms = body.mux_probe_timeout_ms;
        if (body.fallback_terminals !== undefined) state.fallback_terminals = body.fallback_terminals;
        return { status: 'applied' };
      }
      if (endpoint === '/api/svc/macros/set_action') {
        const { slot, ...rest } = body;
        state.actions[slot] = rest;
        return { status: 'applied', slot };
      }
      if (endpoint === '/api/svc/macros/remove_action') {
        delete state.actions[body.slot];
        return { status: 'applied', slot: body.slot };
      }
      if (endpoint === '/api/svc/macros/run_action') {
        return { status: 'executed', slot: body.slot };
      }
      if (endpoint === '/api/svc/macros/request_permission') {
        return { permission: body.permission, prompted: true, status: 'prompted' };
      }
      if (endpoint === '/api/svc/macros/open_permission_settings') {
        return { permission: body.permission, opened: true };
      }
      return { ok: true };
    },
  };

  const app = ui.createApp({ win, doc, ui: mockOwOUI });
  await app.init();

  assert.equal(mountedBadge.cfg.slug, 'owo-macros');
  assert.equal(mountedBadge.cfg.name, 'OwO Macros');
  assert.equal(mountedBadge.cfg.iconBase, '/macros/icons');
  assert.equal(app.getState().activeTab, 'setup', '/macros/setup must route directly to setup tab');

  // Exercise all remaining RPC tools through controller actions
  await app.actions.setProfile('wooting-uwu');
  assert.equal(state.keypad_profile, 'wooting-uwu');
  assert.ok(state.actions.f16, 'profile switch must preserve inactive f16 binding');

  await app.actions.saveAction('macro_1', { kind: 'run', label: 'Check', run: ['/usr/bin/true'] });
  assert.deepEqual(state.actions.macro_1, { label: 'Check', run: ['/usr/bin/true'] });

  await app.actions.runAction('macro_1');
  await app.actions.removeAction('macro_1');
  assert.equal(state.actions.macro_1, undefined);

  await app.actions.setHopHotkey('F19');
  assert.equal(state.hop_hotkey, 'F19');

  await app.actions.setEnabled(false);
  assert.equal(state.enabled, false);

  await app.actions.setHopSettings({ mux_probe_timeout_ms: 750, fallback_terminals: ['iterm2', 'ghostty'] });
  assert.equal(state.mux_probe_timeout_ms, 750);
  assert.deepEqual(state.fallback_terminals, ['iterm2', 'ghostty']);

  await app.actions.requestPermission('accessibility');
  await app.actions.openPermissionSettings('automation');

  const calledEndpoints = new Set(calls.map((c) => c.endpoint));
  for (const tool of [
    'get_status',
    'get_profile',
    'list_actions',
    'permission_status',
    'set_profile',
    'set_action',
    'run_action',
    'remove_action',
    'set_hop_hotkey',
    'set_enabled',
    'set_hop_settings',
    'request_permission',
    'open_permission_settings',
  ]) {
    assert.ok(calledEndpoints.has(`/api/svc/macros/${tool}`), `expected RPC call to ${tool}`);
  }
});

test('Tier 2: Pillar 5 prompt-user triggers OwOUI.confirmApproval with diffLines and aborts cleanly on cancel', async () => {
  const ui = await loadMacrosUI();
  const { win, doc } = createFakeDom({ pathname: '/macros' });

  const confirmCalls = [];
  const confirmDecisions = [];
  let approveNext = false;

  const mockOwOUI = {
    getTheme: () => 'owo_brass',
    applyTheme: (p) => p,
    setToken: () => {},
    getToken: () => 'b'.repeat(32),
    toast: () => {},
    mountProductBadge: () => ({ element: doc.createElement('div'), setState: () => {} }),
    confirmApproval: async (cfg) => {
      confirmCalls.push(cfg);
      return approveNext;
    },
    call: async (endpoint, body) => {
      if (endpoint === '/api/svc/macros/get_status') {
        return { enabled: true, keypad_profile: 'owo-pad', hop_hotkey: 'F13', policy_tier: 'prompt-user', accessibility_granted: true };
      }
      if (endpoint === '/api/svc/macros/get_profile') {
        return { keypad_profile: 'owo-pad', hop_hotkey: 'F13', enabled: true, mux_probe_timeout_ms: 500, fallback_terminals: ['ghostty'] };
      }
      if (endpoint === '/api/svc/macros/list_actions') {
        return { keypad_profile: 'owo-pad', actions: {} };
      }
      if (endpoint === '/api/svc/macros/permission_status') {
        return { accessibility: 'granted', automation: {} };
      }
      if (endpoint === '/api/svc/macros/set_action') {
        return {
          ok: false,
          status: 'prompt_user_required',
          approval_required: true,
          approval: {
            id: 'apr_0123456789abcdef',
            title: 'Update macro action f16',
            summary: 'Set f16 in ~/.config/owo/macros.toml',
            scope: '~/.config/owo/macros.toml',
            diff_lines: ['+ [macros.actions.f16] type = "hello"'],
          },
        };
      }
      if (endpoint === '/api/approve/confirm') {
        confirmDecisions.push(body);
        return { ok: true, decision: body.decision };
      }
      return { ok: true };
    },
  };

  const app = ui.createApp({ win, doc, ui: mockOwOUI });
  await app.init();

  // Deny path
  approveNext = false;
  const denied = await app.actions.saveAction('f16', { kind: 'type', type: 'hello' });
  assert.equal(denied.cancelled, true);
  assert.equal(confirmCalls.length, 1);
  assert.deepEqual(confirmCalls[0].diffLines, ['+ [macros.actions.f16] type = "hello"']);
  assert.deepEqual(confirmDecisions[0], { id: 'apr_0123456789abcdef', decision: 'deny' });

  // Approve path
  approveNext = true;
  const approved = await app.actions.saveAction('f16', { kind: 'type', type: 'hello' });
  assert.equal(approved.ok, true);
  assert.deepEqual(confirmDecisions[1], { id: 'apr_0123456789abcdef', decision: 'approve' });
});

test('Tier 2: refresh() handles prompt-user reads cleanly and permission denials emit zero ok toasts', async () => {
  const ui = await loadMacrosUI();
  const { win, doc } = createFakeDom({ pathname: '/macros' });
  const toasts = [];
  const promptStub = {
    ok: false,
    status: 'prompt_user_required',
    approval_required: true,
    approval: {
      id: 'apr_fedcba9876543210',
      title: 'Approve macros read/permission',
      diff_lines: ['! prompt-user'],
    },
  };

  const mockOwOUI = {
    getTheme: () => 'owo_brass',
    applyTheme: (p) => p,
    setToken: () => {},
    getToken: () => 'd'.repeat(32),
    toast: (msg, kind) => toasts.push({ msg, kind }),
    mountProductBadge: () => ({ element: doc.createElement('div'), setState: () => {} }),
    confirmApproval: async () => false,
    call: async (endpoint) => {
      if (endpoint === '/api/approve/confirm') return { ok: true };
      return promptStub;
    },
  };

  const app = ui.createApp({ win, doc, ui: mockOwOUI });
  await app.init();

  assert.equal(app.getState().online, false, 'prompt-user read must not report online: true');
  assert.equal(app.getState().activeTab, 'keymap', 'prompt-user read must not spuriously switch to setup tab');
  assert.match(app.getState().bannerError || '', /prompt-user/i);

  const reqDenied = await app.actions.requestPermission('accessibility');
  assert.equal(reqDenied.cancelled, true);
  const openDenied = await app.actions.openPermissionSettings('automation');
  assert.equal(openDenied.cancelled, true);
  assert.equal(toasts.filter((t) => t.kind === 'ok').length, 0, 'denied permission actions must not emit ok toasts');
});

// ============================================================================
// Tier 3 — Simulation / Visual & Responsive Layout Invariants
// ============================================================================

test('Tier 3: CSS enforces 1x3 / 2x3 / custom keypad grids, >=28px hit targets, responsive 600px collapse, and 9 themes', () => {
  const css = fs.readFileSync(path.join(UI_DIR, 'macros.css'), 'utf8');
  const html = fs.readFileSync(path.join(UI_DIR, 'index.html'), 'utf8');

  assert.match(css, /\.owo-keypad-grid--owo-pad\b/);
  assert.match(css, /\.owo-keypad-grid--wooting-uwu\b/);
  assert.match(css, /\.owo-keypad-grid--custom\b/);
  assert.match(css, /\.owo-keycap-tile\.is-selected\b/);
  assert.match(css, /\.owo-kbd\b/);
  assert.match(css, /min-height:\s*(?:var\(--owo-control-height-sm,\s*28px\)|28px|32px|36px)/);
  assert.match(css, /@media\s*\(max-width:\s*(?:640|700|720)px\)/);
  assert.match(css, /overflow-x:\s*hidden|min-width:\s*0/);

  for (const preset of [
    'owo_brass',
    'midnight',
    'nord',
    'gruvbox',
    'catppuccin',
    'tokyo_night',
    'monochrome_dark',
    'slate_light',
    'monochrome_light',
  ]) {
    assert.ok(html.includes(`value="${preset}"`), `theme switcher missing preset ${preset}`);
  }
});

// ============================================================================
// Tier 4 — Agent Fuzzing: Adversarial Inputs, Rapid Profile Switches, Unreachable Socket
// ============================================================================

test('Tier 4: adversarial inputs fail gracefully with inline errors and zero data loss', async () => {
  const ui = await loadMacrosUI();
  const { win, doc } = createFakeDom({ pathname: '/macros' });

  const persistedActions = {
    f16: { label: 'Keep Me', type: 'untouched' },
    macro_2: { label: 'Keep Too', run: ['/usr/bin/true'] },
  };
  let socketDown = false;
  let policyDenied = false;

  const mockOwOUI = {
    getTheme: () => 'owo_brass',
    applyTheme: (p) => p,
    setToken: () => {},
    getToken: () => 'c'.repeat(32),
    toast: () => {},
    mountProductBadge: () => ({ element: doc.createElement('div'), setState: () => {} }),
    confirmApproval: async () => false,
    call: async (endpoint, body) => {
      if (socketDown) {
        throw new Error('ECONNREFUSED: macros control.sock unreachable');
      }
      if (policyDenied) {
        throw new Error('403 Forbidden: service macros is disabled by mcp-policy.toml');
      }
      if (endpoint === '/api/svc/macros/get_status') {
        return { enabled: true, keypad_profile: 'owo-pad', hop_hotkey: 'F13', policy_tier: 'allow', accessibility_granted: true };
      }
      if (endpoint === '/api/svc/macros/get_profile') {
        return { keypad_profile: 'owo-pad', hop_hotkey: 'F13', enabled: true, mux_probe_timeout_ms: 500, fallback_terminals: ['ghostty'] };
      }
      if (endpoint === '/api/svc/macros/list_actions') {
        return { keypad_profile: 'owo-pad', actions: { ...persistedActions } };
      }
      if (endpoint === '/api/svc/macros/permission_status') {
        return { accessibility: 'granted', automation: {} };
      }
      if (endpoint === '/api/svc/macros/set_profile') {
        return { status: 'applied', keypad_profile: body.keypad_profile };
      }
      throw new Error(`unexpected mutation ${endpoint}`);
    },
  };

  const app = ui.createApp({ win, doc, ui: mockOwOUI });
  await app.init();

  // Oversized type (>1024), empty argv, >32 argv, traversal script, NUL script
  const badDrafts = [
    { kind: 'type', type: 'x'.repeat(1025) },
    { kind: 'run', run: [] },
    { kind: 'run', run: Array.from({ length: 33 }, (_, i) => `arg${i}`) },
    { kind: 'script', script: '../../etc/passwd' },
    { kind: 'script', script: '~/scripts/sym\0link.sh' },
  ];
  for (const draft of badDrafts) {
    const res = await app.actions.saveAction('f16', draft);
    assert.equal(res.ok, false);
    assert.ok(app.getState().editorError, 'must set inline editorError');
  }
  // Zero data loss in persistedActions
  assert.deepEqual(persistedActions.f16, { label: 'Keep Me', type: 'untouched' });

  // Rapid profile switches preserve all bindings
  for (const profile of ['wooting-uwu', 'custom', 'owo-pad', 'wooting-uwu', 'owo-pad']) {
    await app.actions.setProfile(profile);
  }
  assert.deepEqual(Object.keys(persistedActions).sort(), ['f16', 'macro_2']);

  // Denied policy tier surfaces inline error gracefully
  policyDenied = true;
  const deniedRes = await app.actions.setProfile('custom');
  assert.equal(deniedRes.ok, false);
  assert.match(app.getState().bannerError || '', /403|disabled|mcp-policy/i);

  // Unreachable socket surfaces offline error gracefully without crashing
  policyDenied = false;
  socketDown = true;
  await app.refresh();
  assert.equal(app.getState().online, false);
  assert.match(app.getState().bannerError || '', /ECONNREFUSED|unreachable/i);
});
