#!/usr/bin/env node
// Tier 1 (Unit) & Tier 4 (Agent Fuzzing) tests for the OwO Macros UI bundle (`ui/`).
// Runs with zero external dependencies (Node 18+ built-ins only).
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..');
const uiDir = path.join(repoRoot, 'ui');

let passed = 0;
let failed = 0;

function test(name, fn) {
  try {
    fn();
    passed += 1;
    console.log(`PASS  ${name}`);
  } catch (err) {
    failed += 1;
    console.error(`FAIL  ${name}: ${err && err.message ? err.message : err}`);
  }
}

// Load pure core module
const corePath = path.join(uiDir, 'macros_core.js');
let core = null;
try {
  const mod = await import(corePath);
  core = mod.default || mod;
} catch (err) {
  console.error(`FAIL  could not load ui/macros_core.js: ${err.message}`);
  process.exit(1);
}

// ---------------------------------------------------------------------------
// Tier 1: Manifest, Bundle Integrity & Strict-CSP Static Checks
// ---------------------------------------------------------------------------

test('owo-component.json aligns schema path, bundle_dir, icon, and allow policy', () => {
  const manifest = JSON.parse(fs.readFileSync(path.join(repoRoot, 'owo-component.json'), 'utf8'));
  assert.equal(manifest.config_schema_path, 'schemas/v1/macros.schema.json');
  assert.equal(manifest.default_policy_tier, 'allow');
  assert.equal(manifest.ui_surface.surface, 'macros');
  assert.equal(manifest.ui_surface.title, 'OwO Macros');
  assert.equal(manifest.ui_surface.bundle_dir, 'ui');
  assert.equal(manifest.ui_surface.icon, '/icons/owo-macros.svg');
});

test('ui/bundle-manifest.json satisfies owo-control fail-closed SHA-256 contract', () => {
  const manifestPath = path.join(uiDir, 'bundle-manifest.json');
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  assert.equal(manifest.schemaVersion, 1);
  assert.equal(manifest.surface, 'macros');
  assert.equal(typeof manifest.version, 'string');
  assert.ok(manifest.version.trim().length > 0);
  assert.equal(manifest.entry, 'index.html');
  assert.ok(manifest.files && typeof manifest.files === 'object');
  assert.ok(Object.prototype.hasOwnProperty.call(manifest.files, 'index.html'));

  const expectedFiles = fs.readdirSync(uiDir)
    .filter((f) => f !== 'bundle-manifest.json' && !f.startsWith('.'))
    .sort();
  assert.deepEqual(Object.keys(manifest.files).sort(), expectedFiles);

  for (const [rel, meta] of Object.entries(manifest.files)) {
    assert.ok(!rel.includes('..') && !path.isAbsolute(rel), `unsafe path ${rel}`);
    const full = path.join(uiDir, rel);
    const bytes = fs.readFileSync(full);
    assert.equal(meta.bytes, bytes.length, `${rel} byte count mismatch`);
    const digest = crypto.createHash('sha256').update(bytes).digest('hex');
    assert.equal(meta.sha256, digest, `${rel} sha256 mismatch`);
  }
});

test('ui/index.html is strict-CSP compliant with canonical favicon, title, and Wave 0 assets', () => {
  const html = fs.readFileSync(path.join(uiDir, 'index.html'), 'utf8');
  assert.ok(html.includes('data-owo-theme="owo_brass"'), 'missing data-owo-theme="owo_brass"');
  assert.ok(html.includes('name="color-scheme" content="dark"'), 'missing color-scheme meta');
  assert.ok(html.includes('<title>OwO Macros</title>'), 'missing OwO Macros title');
  assert.ok(html.includes('href="/icons/owo-macros.svg"'), 'missing owo-macros.svg favicon');
  assert.ok(html.includes('href="/tokens.css"'), 'missing /tokens.css');
  assert.ok(html.includes('href="/themes.css"'), 'missing /themes.css');
  assert.ok(html.includes('href="/owo-ui.css"'), 'missing /owo-ui.css');
  assert.ok(html.includes('src="/owo-ui.js"'), 'missing /owo-ui.js');
  assert.ok(!/<script(?![^>]*\bsrc=)[^>]*>/i.test(html), 'inline <script> forbidden by strict CSP');
  assert.ok(!/\sstyle\s*=/i.test(html), 'inline style attribute forbidden by strict CSP');
  assert.ok(!/\son[a-z]+\s*=/i.test(html), 'inline event handler forbidden by strict CSP');
  assert.ok(!/https?:\/\//i.test(html), 'external network URL forbidden');
});

test('ui/app.js and ui/macros_core.js contain zero innerHTML, eval, or external URLs', () => {
  for (const file of ['app.js', 'macros_core.js']) {
    const src = fs.readFileSync(path.join(uiDir, file), 'utf8');
    assert.ok(!/\.innerHTML\s*=/.test(src), `${file} must not assign innerHTML`);
    assert.ok(!/\beval\s*\(/.test(src), `${file} must not call eval`);
    assert.ok(!/\bnew\s+Function\b/.test(src), `${file} must not call new Function`);
    assert.ok(!/https?:\/\//i.test(src), `${file} must not contain external URLs`);
  }
});

test('embedded chrome contract: .owo-sidebar 2-tab switcher (Keymap / Setup), syncEmbeddedMode, zero hardcoded hexes', () => {
  const html = fs.readFileSync(path.join(uiDir, 'index.html'), 'utf8');
  assert.ok(!html.includes('owo-shell--no-sidebar'), 'shell must not use owo-shell--no-sidebar; .owo-sidebar collapses to 32px tab strip when embedded');
  assert.ok(/<nav[^>]*class="[^"]*\bowo-sidebar\b[^"]*"[^>]*id="macros-tabs"/.test(html), 'expected <nav class="owo-sidebar" id="macros-tabs">');
  assert.ok(html.includes('id="tab-keymap"'), 'missing tab-keymap');
  assert.ok(html.includes('id="tab-setup"'), 'missing tab-setup');
  assert.ok(html.includes('id="btn-capture-trigger"'), 'missing live key capture trigger button');
  assert.ok(html.includes('id="btn-reload-config"'), 'missing reload config control on Setup tab');
  assert.ok(!html.includes('theme-select'), 'redundant theme picker forbidden');

  const css = fs.readFileSync(path.join(uiDir, 'app.css'), 'utf8');
  assert.ok(!/#[0-9a-fA-F]{3,8}\b/.test(css), 'ui/app.css must contain zero hardcoded hex colors');

  const appJs = fs.readFileSync(path.join(uiDir, 'app.js'), 'utf8');
  assert.ok(appJs.includes('syncEmbeddedMode'), 'ui/app.js must call OwOUI.syncEmbeddedMode()');
  assert.ok(
    appJs.includes('window.location.pathname + window.location.search'),
    'bootstrapToken replaceState must preserve window.location.search (?embedded=1)'
  );
});

test('formatCapturedKeyChord formats modifiers, Hyper chord, function keys, and ignores bare modifiers', () => {
  assert.equal(core.formatCapturedKeyChord({ key: 'Shift', shiftKey: true }), null);
  assert.equal(core.formatCapturedKeyChord({ key: 'Meta', metaKey: true }), null);
  assert.equal(core.formatCapturedKeyChord({ key: 'F16' }), 'F16');
  assert.equal(core.formatCapturedKeyChord({ key: 'm', metaKey: true, shiftKey: true }), '⇧⌘M');
  assert.equal(
    core.formatCapturedKeyChord({ key: 'a', ctrlKey: true, altKey: true, shiftKey: true, metaKey: true }),
    'Hyper+A'
  );
  assert.equal(core.formatCapturedKeyChord({ key: ' ', altKey: true }), '⌥Space');
});

test('buildInterceptRules and deriveEmbeddedStatusPill derive live Setup and subnav state', () => {
  const rules = core.buildInterceptRules({
    hopHotkey: 'F13',
    enabled: true,
    profile: 'owo-pad',
    actions: {
      f16: { label: 'Approve', type: 'owo.approvals.accept' },
      macro_1: { label: 'Other Profile', type: 'ignored' },
    },
  });
  assert.equal(rules.length, 2);
  assert.equal(rules[0].trigger, 'F13');
  assert.equal(rules[1].trigger, 'F16');
  assert.equal(rules[1].label, 'Approve');

  const keymapPill = core.deriveEmbeddedStatusPill('keymap', { enabled: true }, true, { accessibility: 'granted' });
  assert.equal(keymapPill.label, 'System-Wide Intercept');

  const setupPill = core.deriveEmbeddedStatusPill('setup', { enabled: true }, true, { accessibility: 'granted' });
  assert.equal(setupPill.label, 'CGEventTap Active');
  assert.equal(setupPill.pillClass, 'owo-pill--happy');

  const setupMissing = core.deriveEmbeddedStatusPill('setup', { enabled: true }, true, { accessibility: 'not_granted' });
  assert.equal(setupMissing.pillClass, 'owo-pill--alert');
});

// ---------------------------------------------------------------------------
// Tier 1: Pure Core Logic (Profiles, Collisions, oneOf, Hop Settings, Routes)
// ---------------------------------------------------------------------------

test('profile-to-slot mapping covers owo-pad (3-key), wooting-uwu (6-key), and custom (8-key)', () => {
  const pad = core.slotsForProfile('owo-pad', {});
  assert.deepEqual(pad.map((s) => s.slot), ['f16', 'f17', 'f18']);
  assert.deepEqual(pad.map((s) => s.keyName), ['F16', 'F17', 'F18']);

  const uwu = core.slotsForProfile('wooting-uwu', {});
  assert.deepEqual(uwu.map((s) => s.slot), ['macro_1', 'macro_2', 'macro_3', 'macro_4', 'macro_5', 'macro_6']);
  assert.deepEqual(uwu.map((s) => s.keyName), ['F14', 'F15', 'F16', 'F17', 'F18', 'F19']);

  const custom = core.slotsForProfile('custom', {});
  assert.equal(custom.length, 8);
  assert.deepEqual(
    custom.map((s) => s.slot),
    ['macro_1', 'macro_2', 'macro_3', 'macro_4', 'macro_5', 'macro_6', 'macro_7', 'macro_8']
  );
  assert.equal(custom[6].keyName, 'F20');
  assert.equal(custom[7].keyName, 'F12');
});

test('inactiveBindingsForProfile preserves bindings from other profiles non-destructively', () => {
  const actions = {
    f16: { label: 'Build', type: 'cargo test\n' },
    macro_1: { label: 'Status', run: ['/usr/bin/git', 'status'] },
    macro_7: { label: 'Deploy', script: '~/.config/owo/scripts/deploy.sh' },
  };
  const inactivePad = core.inactiveBindingsForProfile('owo-pad', actions);
  assert.deepEqual(inactivePad.map((e) => e.slot), ['macro_1', 'macro_7']);

  const inactiveUwu = core.inactiveBindingsForProfile('wooting-uwu', actions);
  assert.deepEqual(inactiveUwu.map((e) => e.slot), ['f16', 'macro_7']);

  const inactiveCustom = core.inactiveBindingsForProfile('custom', actions);
  assert.deepEqual(inactiveCustom.map((e) => e.slot), ['f16']);
});

test('detectHopCollision detects collisions with active profile slots only', () => {
  assert.equal(core.detectHopCollision('F13', 'owo-pad', {}), null);
  const hitPad = core.detectHopCollision('f16', 'owo-pad', {});
  assert.ok(hitPad && hitPad.slot === 'f16' && hitPad.keyName === 'F16');

  // F14 collides on wooting-uwu (macro_1 -> F14) but not on owo-pad
  assert.equal(core.detectHopCollision('F14', 'owo-pad', {}), null);
  const hitUwu = core.detectHopCollision('F14', 'wooting-uwu', {});
  assert.ok(hitUwu && hitUwu.slot === 'macro_1' && hitUwu.keyName === 'F14');

  // F12 collides on custom (macro_8 -> F12)
  const hitCustom = core.detectHopCollision('F12', 'custom', {});
  assert.ok(hitCustom && hitCustom.slot === 'macro_8' && hitCustom.keyName === 'F12');
});

test('validateAndBuildActionPayload enforces strict oneOf (type XOR run XOR script)', () => {
  const typeRes = core.validateAndBuildActionPayload({
    slot: 'f16',
    kind: 'type',
    label: 'Greet',
    type: 'hello world',
  });
  assert.equal(typeRes.ok, true);
  assert.deepEqual(typeRes.payload, { slot: 'f16', label: 'Greet', type: 'hello world' });

  const runRes = core.validateAndBuildActionPayload({
    slot: 'macro_2',
    kind: 'run',
    label: '',
    run: ['/usr/bin/env', 'true'],
  });
  assert.equal(runRes.ok, true);
  assert.deepEqual(runRes.payload, { slot: 'macro_2', run: ['/usr/bin/env', 'true'] });
  assert.equal('label' in runRes.payload, false);

  const scriptRes = core.validateAndBuildActionPayload({
    slot: 'macro_3',
    kind: 'script',
    label: 'Scratch',
    script: '~/.config/owo/scripts/scratch.sh',
  });
  assert.equal(scriptRes.ok, true);
  assert.deepEqual(scriptRes.payload, {
    slot: 'macro_3',
    label: 'Scratch',
    script: '~/.config/owo/scripts/scratch.sh',
  });
});

test('fallback terminals reordering and mux_probe_timeout_ms validation', () => {
  const movedDown = core.moveFallbackTerminal(['ghostty', 'iterm2', 'terminal'], 0, 1);
  assert.deepEqual(movedDown, ['iterm2', 'ghostty', 'terminal']);

  const movedUp = core.moveFallbackTerminal(['ghostty', 'iterm2', 'terminal'], 2, -1);
  assert.deepEqual(movedUp, ['ghostty', 'terminal', 'iterm2']);

  assert.equal(core.validateHopSettings({ mux_probe_timeout_ms: 500, fallback_terminals: ['ghostty', 'iterm2'] }).ok, true);
  assert.equal(core.validateHopSettings({ mux_probe_timeout_ms: 25, fallback_terminals: ['ghostty'] }).ok, false);
  assert.equal(core.validateHopSettings({ mux_probe_timeout_ms: 2500, fallback_terminals: ['ghostty'] }).ok, false);
  assert.equal(core.validateHopSettings({ mux_probe_timeout_ms: 500, fallback_terminals: ['ghostty', 'ghostty'] }).ok, false);
});

test('resolveInitialTab honors /macros/setup, #/setup, and missing Accessibility permission', () => {
  assert.equal(core.resolveInitialTab('/macros/setup', '', true), 'setup');
  assert.equal(core.resolveInitialTab('/macros', '#/setup', true), 'setup');
  assert.equal(core.resolveInitialTab('/macros', '', false), 'setup');
  assert.equal(core.resolveInitialTab('/macros', '', true), 'keymap');
});

test('extractApprovalRequest recognizes both owo-control and daemon prompt-user payloads', () => {
  const fromControl = core.extractApprovalRequest({
    ok: false,
    approval_required: true,
    approval: {
      id: 'apr_1234567890abcdef',
      title: 'Update macro action f16',
      badge: 'prompt-user',
      summary: 'Set f16 in ~/.config/owo/macros.toml',
      scope: '~/.config/owo/macros.toml',
      diff_lines: ['- [macros.actions.f16] type "old"', '+ [macros.actions.f16] type "new"'],
      danger: false,
    },
  });
  assert.ok(fromControl);
  assert.equal(fromControl.id, 'apr_1234567890abcdef');
  assert.equal(fromControl.diffLines.length, 2);

  assert.equal(core.extractApprovalRequest({ status: 'applied' }), null);
});

// ---------------------------------------------------------------------------
// Tier 4: Agent Fuzzing (Adversarial Inputs)
// ---------------------------------------------------------------------------

test('fuzz: rejects oversized type (>1024), empty type, and oversized label (>64)', () => {
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f16', kind: 'type', type: '' }).ok, false);
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f16', kind: 'type', type: 'a'.repeat(1025) }).ok, false);
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f16', kind: 'type', type: 'a'.repeat(1024) }).ok, true);
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f16', kind: 'type', type: 'ok', label: 'x'.repeat(65) }).ok, false);
});

test('fuzz: rejects empty run argv, >32 args, empty arg element, and >512 char arg', () => {
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f16', kind: 'run', run: [] }).ok, false);
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f16', kind: 'run', run: [''] }).ok, false);
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f16', kind: 'run', run: Array(33).fill('x') }).ok, false);
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f16', kind: 'run', run: Array(32).fill('x') }).ok, true);
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f16', kind: 'run', run: ['a'.repeat(513)] }).ok, false);
});

test('fuzz: rejects .. path traversal, null bytes, control chars, and >512 script paths', () => {
  const badScripts = [
    '',
    '../evil.sh',
    'a/../b.sh',
    '/tmp/../etc/passwd',
    'scripts/..',
    'bad\x00path.sh',
    'bad\npath.sh',
    'a'.repeat(513),
  ];
  for (const script of badScripts) {
    const res = core.validateAndBuildActionPayload({ slot: 'f16', kind: 'script', script });
    assert.equal(res.ok, false, `expected rejection for script=${JSON.stringify(script)}`);
  }
});

test('fuzz: rejects invalid slots and multi-kind payloads', () => {
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f99', kind: 'type', type: 'hi' }).ok, false);
  assert.equal(core.validateAndBuildActionPayload({ slot: 'f16', kind: 'bogus', type: 'hi' }).ok, false);
  // Even if caller passes extra fields from another kind, built payload strictly enforces oneOf
  const res = core.validateAndBuildActionPayload({
    slot: 'f16',
    kind: 'type',
    type: 'safe',
    run: ['/bin/echo'],
    script: '/tmp/x.sh',
  });
  assert.equal(res.ok, true);
  assert.deepEqual(Object.keys(res.payload).sort(), ['slot', 'type']);
});

test('fuzz: rapid profile switches preserve all bound actions across profiles', () => {
  const actions = {
    f16: { type: 'one' },
    f17: { run: ['/usr/bin/true'] },
    macro_1: { script: '~/.config/owo/s1.sh' },
    macro_6: { type: 'six' },
    macro_8: { type: 'eight' },
  };
  for (const profile of ['owo-pad', 'wooting-uwu', 'custom', 'owo-pad', 'custom', 'wooting-uwu']) {
    const active = core.slotsForProfile(profile, actions).filter((s) => actions[s.slot]);
    const inactive = core.inactiveBindingsForProfile(profile, actions);
    const total = new Set([...active.map((s) => s.slot), ...inactive.map((s) => s.slot)]);
    assert.equal(total.size, Object.keys(actions).length, `lost bindings on profile=${profile}`);
  }
});

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed > 0 ? 1 : 0);
