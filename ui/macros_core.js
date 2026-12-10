/* Pure functional core for the OwO Macros WebView UI.
 * Zero DOM, zero network, zero side effects; shared by ui/app.js and tests/ui_tests.mjs. */
(function initOwOMacrosCore(root) {
  'use strict';

  const VALID_SLOTS = Object.freeze([
    'f16', 'f17', 'f18',
    'macro_1', 'macro_2', 'macro_3', 'macro_4',
    'macro_5', 'macro_6', 'macro_7', 'macro_8',
  ]);

  const SLOT_KEY_NAMES = Object.freeze({
    f16: 'F16',
    f17: 'F17',
    f18: 'F18',
    macro_1: 'F14',
    macro_2: 'F15',
    macro_3: 'F16',
    macro_4: 'F17',
    macro_5: 'F18',
    macro_6: 'F19',
    macro_7: 'F20',
    macro_8: 'F12',
  });

  const SLOT_DISPLAY_CODES = Object.freeze({
    f16: 'K1',
    f17: 'K2',
    f18: 'K3',
    macro_1: 'M1',
    macro_2: 'M2',
    macro_3: 'M3',
    macro_4: 'M4',
    macro_5: 'M5',
    macro_6: 'M6',
    macro_7: 'M7',
    macro_8: 'M8',
  });

  const PROFILE_SLOTS = Object.freeze({
    'owo-pad': Object.freeze(['f16', 'f17', 'f18']),
    'wooting-uwu': Object.freeze(['macro_1', 'macro_2', 'macro_3', 'macro_4', 'macro_5', 'macro_6']),
    custom: Object.freeze(['macro_1', 'macro_2', 'macro_3', 'macro_4', 'macro_5', 'macro_6', 'macro_7', 'macro_8']),
  });

  const PROFILES = Object.freeze([
    {
      id: 'owo-pad',
      label: 'OwO Pad (3-key)',
      shortLabel: 'OwO Pad',
      deviceTitle: 'OwO Pad (3-Key + Encoder)',
      gridClass: 'owo-keypad-grid--pad',
    },
    {
      id: 'wooting-uwu',
      label: 'Wooting UwU (6-key)',
      shortLabel: 'Wooting UwU',
      deviceTitle: 'Wooting UwU (Rapid Trigger)',
      gridClass: 'owo-keypad-grid--uwu',
    },
    {
      id: 'custom',
      label: 'Custom (8-key)',
      shortLabel: 'Custom HID',
      deviceTitle: 'Any USB HID / QMK / Keyboard',
      gridClass: 'owo-keypad-grid--custom',
    },
  ]);

  const FUNCTION_KEYS = Object.freeze(
    Array.from({ length: 20 }, (_, i) => `F${i + 1}`)
  );

  const FALLBACK_TERMINALS = Object.freeze([
    { id: 'ghostty', label: 'Ghostty', bundleId: 'com.mitchellh.ghostty' },
    { id: 'iterm2', label: 'iTerm2', bundleId: 'com.googlecode.iterm2' },
    { id: 'terminal', label: 'Terminal.app', bundleId: 'com.apple.Terminal' },
  ]);

  const VALID_TERMINAL_IDS = Object.freeze(new Set(FALLBACK_TERMINALS.map((t) => t.id)));

  function normalizeProfile(raw) {
    return Object.prototype.hasOwnProperty.call(PROFILE_SLOTS, raw) ? raw : 'owo-pad';
  }

  function actionKindOf(action) {
    if (!action || typeof action !== 'object') {
      return null;
    }
    if (typeof action.type === 'string') {
      return 'type';
    }
    if (Array.isArray(action.run)) {
      return 'run';
    }
    if (typeof action.script === 'string') {
      return 'script';
    }
    return null;
  }

  function slotsForProfile(profileId, actionsMap) {
    const profile = normalizeProfile(profileId);
    const actions = actionsMap && typeof actionsMap === 'object' ? actionsMap : {};
    return PROFILE_SLOTS[profile].map((slot) => ({
      slot,
      keyName: SLOT_KEY_NAMES[slot],
      action: actions[slot] || null,
      kind: actionKindOf(actions[slot]),
    }));
  }

  function inactiveBindingsForProfile(profileId, actionsMap) {
    const profile = normalizeProfile(profileId);
    const activeSet = new Set(PROFILE_SLOTS[profile]);
    const actions = actionsMap && typeof actionsMap === 'object' ? actionsMap : {};
    return VALID_SLOTS
      .filter((slot) => !activeSet.has(slot) && actions[slot])
      .map((slot) => ({
        slot,
        keyName: SLOT_KEY_NAMES[slot],
        action: actions[slot],
        kind: actionKindOf(actions[slot]),
      }));
  }

  function detectHopCollision(hopHotkey, profileId, actionsMap) {
    if (typeof hopHotkey !== 'string') {
      return null;
    }
    const normalized = hopHotkey.trim().toUpperCase();
    if (!normalized) {
      return null;
    }
    const activeSlots = slotsForProfile(profileId, actionsMap);
    const hit = activeSlots.find((entry) => entry.keyName === normalized);
    return hit ? { slot: hit.slot, keyName: hit.keyName } : null;
  }

  function hasControlChars(text) {
    for (let i = 0; i < text.length; i += 1) {
      const code = text.charCodeAt(i);
      if (code < 0x20 || code === 0x7f) {
        return true;
      }
    }
    return false;
  }

  function validateScriptPath(raw) {
    if (typeof raw !== 'string' || raw.length === 0) {
      return 'Script path is required.';
    }
    if (raw.length > 512) {
      return 'Script path must be 512 characters or fewer.';
    }
    if (hasControlChars(raw)) {
      return 'Script path must not contain control characters.';
    }
    const segments = raw.split(/[\\/]/);
    if (segments.includes('..')) {
      return 'Script path must not contain ".." path traversal segments.';
    }
    return null;
  }

  function validateAndBuildActionPayload(input) {
    if (!input || typeof input !== 'object') {
      return { ok: false, error: 'Action input must be an object.' };
    }
    if (!VALID_SLOTS.includes(input.slot)) {
      return { ok: false, error: 'Slot must be f16–f18 or macro_1–macro_8.' };
    }

    const payload = { slot: input.slot };
    if (typeof input.label === 'string' && input.label.trim().length > 0) {
      const label = input.label.trim();
      if (label.length > 64) {
        return { ok: false, error: 'Label must be 64 characters or fewer.' };
      }
      payload.label = label;
    }

    if (input.kind === 'type') {
      if (typeof input.type !== 'string' || input.type.length === 0) {
        return { ok: false, error: 'Text to type must be at least 1 character.' };
      }
      if (input.type.length > 1024) {
        return { ok: false, error: 'Text to type must be 1024 characters or fewer.' };
      }
      payload.type = input.type;
      return { ok: true, payload };
    }

    if (input.kind === 'run') {
      if (!Array.isArray(input.run) || input.run.length === 0) {
        return { ok: false, error: 'Command argv requires at least 1 argument.' };
      }
      if (input.run.length > 32) {
        return { ok: false, error: 'Command argv allows at most 32 arguments.' };
      }
      const cleaned = [];
      for (let i = 0; i < input.run.length; i += 1) {
        const arg = input.run[i];
        if (typeof arg !== 'string' || arg.length === 0) {
          return { ok: false, error: `Argument #${i + 1} must not be empty.` };
        }
        if (arg.length > 512) {
          return { ok: false, error: `Argument #${i + 1} must be 512 characters or fewer.` };
        }
        cleaned.push(arg);
      }
      payload.run = cleaned;
      return { ok: true, payload };
    }

    if (input.kind === 'script') {
      const err = validateScriptPath(input.script);
      if (err) {
        return { ok: false, error: err };
      }
      payload.script = input.script;
      return { ok: true, payload };
    }

    return { ok: false, error: 'Action kind must be "type", "run", or "script".' };
  }

  function moveFallbackTerminal(list, index, delta) {
    if (!Array.isArray(list)) {
      return [];
    }
    const target = index + delta;
    if (index < 0 || index >= list.length || target < 0 || target >= list.length) {
      return list.slice();
    }
    const next = list.slice();
    const tmp = next[index];
    next[index] = next[target];
    next[target] = tmp;
    return next;
  }

  function validateHopSettings(input) {
    if (!input || typeof input !== 'object') {
      return { ok: false, error: 'Hop settings must be an object.' };
    }
    const timeout = Number(input.mux_probe_timeout_ms);
    if (!Number.isInteger(timeout) || timeout < 50 || timeout > 2000) {
      return { ok: false, error: 'Mux probe timeout must be an integer between 50 and 2000 ms.' };
    }
    if (!Array.isArray(input.fallback_terminals) || input.fallback_terminals.length > 4) {
      return { ok: false, error: 'Fallback terminals must be a list of at most 4 entries.' };
    }
    const seen = new Set();
    for (const item of input.fallback_terminals) {
      if (!VALID_TERMINAL_IDS.has(item)) {
        return { ok: false, error: `Unknown fallback terminal "${item}".` };
      }
      if (seen.has(item)) {
        return { ok: false, error: `Duplicate fallback terminal "${item}".` };
      }
      seen.add(item);
    }
    return {
      ok: true,
      payload: {
        mux_probe_timeout_ms: timeout,
        fallback_terminals: input.fallback_terminals.slice(),
      },
    };
  }

  function resolveInitialTab(pathname, hash, accessibilityGranted) {
    const p = typeof pathname === 'string' ? pathname.toLowerCase() : '';
    const h = typeof hash === 'string' ? hash.toLowerCase() : '';
    if (p.endsWith('/setup') || h === '#/setup' || h.startsWith('#/setup?')) {
      return 'setup';
    }
    if (accessibilityGranted === false) {
      return 'setup';
    }
    return 'keymap';
  }

  function extractApprovalRequest(reply) {
    if (!reply || typeof reply !== 'object') {
      return null;
    }
    const card =
      reply.approval_required && reply.approval && typeof reply.approval === 'object'
        ? reply.approval
        : reply.status === 'approval_required' && reply.approval_card && typeof reply.approval_card === 'object'
          ? reply.approval_card
          : null;
    if (!card || typeof card.id !== 'string' || !card.id) {
      return null;
    }
    return {
      id: card.id,
      title: typeof card.title === 'string' ? card.title : 'Confirm OwO Macros change',
      badge: typeof card.badge === 'string' ? card.badge : 'prompt-user',
      summary: typeof card.summary === 'string' ? card.summary : '',
      scope: typeof card.scope === 'string' ? card.scope : '~/.config/owo/macros.toml',
      diffLines: Array.isArray(card.diff_lines) ? card.diff_lines : [],
      danger: Boolean(card.danger),
    };
  }

  function deriveBadgeState(status, reachable) {
    if (!reachable) {
      return { state: 'alert', pillClass: 'owo-pill--alert', label: 'unreachable' };
    }
    if (status && status.config_warning) {
      return { state: 'alert', pillClass: 'owo-pill--alert', label: 'degraded' };
    }
    if (status && status.enabled === false) {
      return { state: 'sleeping', pillClass: 'owo-pill--sleeping', label: 'paused' };
    }
    if (status && status.accessibility_granted === false) {
      return { state: 'thinking', pillClass: 'owo-pill--thinking', label: 'setup' };
    }
    return { state: 'happy', pillClass: 'owo-pill--happy', label: 'running' };
  }

  function describeActionSummary(action) {
    const kind = actionKindOf(action);
    if (kind === 'type') {
      const preview = action.type.replace(/\n/g, '↵');
      return preview.length > 36 ? `${preview.slice(0, 36)}…` : preview;
    }
    if (kind === 'run') {
      const joined = action.run.join(' ');
      return joined.length > 36 ? `${joined.slice(0, 36)}…` : joined;
    }
    if (kind === 'script') {
      return action.script.length > 36 ? `…${action.script.slice(-35)}` : action.script;
    }
    return 'Unassigned';
  }

  const BARE_MODIFIER_KEYS = Object.freeze(
    new Set(['Shift', 'Control', 'Alt', 'Meta', 'CapsLock', 'OS', 'Super', 'Hyper'])
  );

  function formatCapturedKeyChord(eventLike) {
    if (!eventLike || typeof eventLike !== 'object') {
      return null;
    }
    const rawKey = typeof eventLike.key === 'string' ? eventLike.key : '';
    if (!rawKey || BARE_MODIFIER_KEYS.has(rawKey)) {
      return null;
    }

    let keyLabel = rawKey;
    if (rawKey === ' ') {
      keyLabel = 'Space';
    } else if (rawKey.length === 1) {
      keyLabel = rawKey.toUpperCase();
    } else if (/^f([1-9]|1[0-9]|2[0-4])$/i.test(rawKey)) {
      keyLabel = rawKey.toUpperCase();
    }

    const ctrl = Boolean(eventLike.ctrlKey);
    const alt = Boolean(eventLike.altKey);
    const shift = Boolean(eventLike.shiftKey);
    const meta = Boolean(eventLike.metaKey);

    if (ctrl && alt && shift && meta) {
      return `Hyper+${keyLabel}`;
    }

    let prefix = '';
    if (ctrl) prefix += '⌃';
    if (alt) prefix += '⌥';
    if (shift) prefix += '⇧';
    if (meta) prefix += '⌘';
    return `${prefix}${keyLabel}`;
  }

  function buildInterceptRules(input) {
    const cfg = input && typeof input === 'object' ? input : {};
    const hopKey = typeof cfg.hopHotkey === 'string' && cfg.hopHotkey.trim() ? cfg.hopHotkey.trim() : 'F13';
    const enabled = cfg.enabled !== false;
    const rules = [
      {
        trigger: hopKey,
        slot: 'hop',
        label: enabled ? 'OwO Mux / Fallback Hop' : 'OwO Mux Hop (Paused)',
        summary: enabled ? 'OwO Mux → Fallback Terminals' : 'Global hotkeys paused',
        kind: 'hop',
      },
    ];
    const activeSlots = slotsForProfile(cfg.profile, cfg.actions);
    for (const entry of activeSlots) {
      if (!entry.action) {
        continue;
      }
      rules.push({
        trigger: entry.keyName,
        slot: entry.slot,
        label: entry.action.label || SLOT_DISPLAY_CODES[entry.slot] || entry.slot,
        summary: describeActionSummary(entry.action),
        kind: entry.kind || 'action',
      });
    }
    return rules;
  }

  function deriveEmbeddedStatusPill(tab, status, reachable, permissions) {
    if (!reachable) {
      return { label: 'Daemon Offline', pillClass: 'owo-pill--alert' };
    }
    if (tab === 'setup') {
      const acc = permissions && permissions.accessibility;
      if (acc === 'granted') {
        return { label: 'CGEventTap Active', pillClass: 'owo-pill--happy' };
      }
      return { label: 'Accessibility Needed', pillClass: 'owo-pill--alert' };
    }
    if (status && status.enabled === false) {
      return { label: 'Intercept Paused', pillClass: 'owo-pill--sleeping' };
    }
    return { label: 'System-Wide Intercept', pillClass: 'owo-pill--working' };
  }

  const api = Object.freeze({
    VALID_SLOTS,
    SLOT_KEY_NAMES,
    SLOT_DISPLAY_CODES,
    PROFILE_SLOTS,
    PROFILES,
    FUNCTION_KEYS,
    FALLBACK_TERMINALS,
    normalizeProfile,
    actionKindOf,
    slotsForProfile,
    inactiveBindingsForProfile,
    detectHopCollision,
    validateScriptPath,
    validateAndBuildActionPayload,
    moveFallbackTerminal,
    validateHopSettings,
    resolveInitialTab,
    extractApprovalRequest,
    deriveBadgeState,
    describeActionSummary,
    formatCapturedKeyChord,
    buildInterceptRules,
    deriveEmbeddedStatusPill,
  });

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = api;
  }
  if (root && typeof root === 'object') {
    root.OwOMacrosCore = api;
  }
})(typeof globalThis !== 'undefined' ? globalThis : window);
