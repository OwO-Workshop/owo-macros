/* OwO Macros — Zero-Network Local WebView Controller (owo ui macros / OwO Mux --surface macros)
 * Strict-CSP compliant: pure DOM createElement/textContent, zero raw HTML injection, zero external network calls.
 * Talks exclusively to owo-control's same-origin proxy (/api/svc/macros/*, /api/approve/confirm, /api/theme). */

(function initOwOMacrosUI(root) {
  'use strict';

  const STORAGE_TOKEN_KEY = 'owo_ui_session_token';
  const TOKEN_RE = /^[0-9a-f]{32,128}$/i;
  const FUNCTION_KEYS = Object.freeze(
    Array.from({ length: 20 }, (_, i) => `F${i + 1}`)
  );
  const ALL_FALLBACK_TERMINALS = Object.freeze(['ghostty', 'iterm2', 'terminal']);
  const TERMINAL_LABELS = Object.freeze({
    ghostty: 'Ghostty',
    iterm2: 'iTerm2',
    terminal: 'Apple Terminal',
  });
  const TERMINAL_BUNDLES = Object.freeze({
    ghostty: 'com.mitchellh.ghostty',
    iterm2: 'com.googlecode.iterm2',
    terminal: 'com.apple.Terminal',
  });

  const PROFILE_OPTIONS = Object.freeze([
    { id: 'owo-pad', label: 'OwO Pad (3-key)' },
    { id: 'wooting-uwu', label: 'Wooting UwU (6-key)' },
    { id: 'custom', label: 'Custom (8-key)' },
  ]);

  const PROFILE_SLOTS = Object.freeze({
    'owo-pad': Object.freeze(['f16', 'f17', 'f18']),
    'wooting-uwu': Object.freeze(['macro_1', 'macro_2', 'macro_3', 'macro_4', 'macro_5', 'macro_6']),
    custom: Object.freeze([
      'macro_1', 'macro_2', 'macro_3', 'macro_4',
      'macro_5', 'macro_6', 'macro_7', 'macro_8',
    ]),
  });

  const ALL_SLOTS = Object.freeze([
    'f16', 'f17', 'f18',
    'macro_1', 'macro_2', 'macro_3', 'macro_4',
    'macro_5', 'macro_6', 'macro_7', 'macro_8',
  ]);

  const SLOT_KEY_LABELS = Object.freeze({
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

  function slotsForProfile(profile) {
    const slots = PROFILE_SLOTS[profile] || PROFILE_SLOTS['owo-pad'];
    return Array.from(slots);
  }

  function splitActiveAndInactiveBindings(profile, actionsMap) {
    const activeSlots = slotsForProfile(profile);
    const activeSet = new Set(activeSlots);
    const actions = actionsMap && typeof actionsMap === 'object' ? actionsMap : {};
    const inactiveBindings = [];
    for (const slot of ALL_SLOTS) {
      if (!activeSet.has(slot) && actions[slot]) {
        inactiveBindings.push({ slot, action: actions[slot] });
      }
    }
    return { activeSlots, inactiveBindings };
  }

  function detectHopCollision(hopHotkey, profile) {
    const normalized = String(hopHotkey || '').trim().toUpperCase();
    if (!normalized) {
      return { collides: false, conflictingSlots: [] };
    }
    const activeSlots = slotsForProfile(profile);
    const conflictingSlots = activeSlots.filter((slot) => SLOT_KEY_LABELS[slot] === normalized);
    return { collides: conflictingSlots.length > 0, conflictingSlots };
  }

  function actionKindOf(action) {
    if (!action || typeof action !== 'object') return null;
    if (typeof action.type === 'string') return 'type';
    if (Array.isArray(action.run)) return 'run';
    if (typeof action.script === 'string') return 'script';
    return null;
  }

  function summarizeAction(action) {
    const kind = actionKindOf(action);
    if (kind === 'type') return action.type.replace(/\r?\n/g, '↵');
    if (kind === 'run') return action.run.join(' ');
    if (kind === 'script') return action.script;
    return 'Unassigned';
  }

  function hasAsciiControlChar(str) {
    for (let i = 0; i < str.length; i += 1) {
      const code = str.charCodeAt(i);
      if (code < 0x20 || code === 0x7f) return true;
    }
    return false;
  }

  function validateScriptPath(rawPath) {
    if (typeof rawPath !== 'string' || rawPath.length === 0) {
      return 'Script path is required (1..512 characters).';
    }
    if (rawPath.length > 512) {
      return 'Script path must be 512 characters or fewer.';
    }
    if (hasAsciiControlChar(rawPath)) {
      return 'Script path must not contain control or NUL characters.';
    }
    const segments = rawPath.split('/');
    if (segments.includes('..')) {
      return 'Script path must not contain ".." traversal segments.';
    }
    return null;
  }

  function validateAndSerializeSlotAction(slot, draft) {
    if (!ALL_SLOTS.includes(slot)) {
      return { ok: false, error: 'Slot must be f16..f18 or macro_1..macro_8.' };
    }
    if (!draft || typeof draft !== 'object') {
      return { ok: false, error: 'Action draft is required.' };
    }

    const payload = { slot };
    if (draft.label !== undefined && draft.label !== null && String(draft.label).trim() !== '') {
      const label = String(draft.label).trim();
      if (label.length > 64) {
        return { ok: false, error: 'Label must be 1..64 characters.' };
      }
      payload.label = label;
    }

    if (draft.kind === 'type') {
      const text = typeof draft.type === 'string' ? draft.type : '';
      if (text.length < 1 || text.length > 1024) {
        return { ok: false, error: 'Type text must be 1..1024 characters.' };
      }
      payload.type = text;
      return { ok: true, payload };
    }

    if (draft.kind === 'run') {
      const rawArgs = Array.isArray(draft.run) ? draft.run : [];
      if (rawArgs.length < 1 || rawArgs.length > 32) {
        return { ok: false, error: 'Run command requires 1..32 argv entries.' };
      }
      const cleaned = [];
      for (let i = 0; i < rawArgs.length; i += 1) {
        const arg = String(rawArgs[i] ?? '');
        if (arg.length < 1 || arg.length > 512 || arg.includes('\0')) {
          return { ok: false, error: `Argument #${i + 1} must be 1..512 characters with no NUL bytes.` };
        }
        if (i === 0 && (hasAsciiControlChar(arg) || arg.split('/').includes('..'))) {
          return { ok: false, error: 'Command executable (argv[0]) must not contain control characters or ".." traversal.' };
        }
        cleaned.push(arg);
      }
      payload.run = cleaned;
      return { ok: true, payload };
    }

    if (draft.kind === 'script') {
      const script = typeof draft.script === 'string' ? draft.script.trim() : '';
      const err = validateScriptPath(script);
      if (err) {
        return { ok: false, error: err };
      }
      payload.script = script;
      return { ok: true, payload };
    }

    return { ok: false, error: 'Action must specify exactly one kind: type, run, or script.' };
  }

  function validateHopSettings(draft) {
    const out = {};
    if (draft.mux_probe_timeout_ms !== undefined) {
      const n = Number(draft.mux_probe_timeout_ms);
      if (!Number.isInteger(n) || n < 50 || n > 2000) {
        return { ok: false, error: 'Mux probe timeout must be an integer between 50 and 2000 ms.' };
      }
      out.mux_probe_timeout_ms = n;
    }
    if (draft.fallback_terminals !== undefined) {
      if (!Array.isArray(draft.fallback_terminals) || draft.fallback_terminals.length > 4) {
        return { ok: false, error: 'Fallback terminals must contain at most 4 entries.' };
      }
      const seen = new Set();
      for (const term of draft.fallback_terminals) {
        if (!ALL_FALLBACK_TERMINALS.includes(term) || seen.has(term)) {
          return { ok: false, error: `Invalid or duplicate fallback terminal: ${String(term)}` };
        }
        seen.add(term);
      }
      out.fallback_terminals = Array.from(draft.fallback_terminals);
    }
    return { ok: true, payload: out };
  }

  function hydrateFragmentToken(win, ui) {
    if (!win || !ui) {
      return { token: null, subpath: null };
    }
    const hash = win.location && typeof win.location.hash === 'string' ? win.location.hash : '';
    let token = null;
    let subpath = null;

    if (hash.startsWith('#t=')) {
      const match = /^([0-9a-f]{32,128})(?:\/([a-z0-9_-]+))?$/i.exec(hash.slice(3).trim());
      if (match) {
        token = match[1];
        subpath = match[2] ? match[2].toLowerCase() : null;
        try {
          if (win.sessionStorage) win.sessionStorage.setItem(STORAGE_TOKEN_KEY, token);
        } catch (_err) {
          // Ignore restricted storage contexts.
        }
        try {
          if (win.history && typeof win.history.replaceState === 'function') {
            const path = win.location.pathname || '/macros';
            win.history.replaceState(null, '', subpath ? `${path}#/${subpath}` : path);
          }
        } catch (_err) {
          // Ignore restricted history APIs.
        }
      }
    } else if (hash.startsWith('#/')) {
      subpath = hash.slice(2).trim().toLowerCase();
    }

    if (!token) {
      const existing = typeof ui.getToken === 'function' ? ui.getToken() : null;
      if (!existing) {
        try {
          const stored = win.sessionStorage ? win.sessionStorage.getItem(STORAGE_TOKEN_KEY) : null;
          if (stored && TOKEN_RE.test(stored)) token = stored;
        } catch (_err) {
          // Ignore restricted storage contexts.
        }
      }
    }

    if (token && typeof ui.setToken === 'function') {
      try {
        ui.setToken(token);
      } catch (_err) {
        // Fail closed; API calls will report missing/invalid token.
      }
    }
    return { token, subpath };
  }

  function resolveInitialTab({ pathname, hashSubpath, accessibilityGranted, userSelectedTab }) {
    if (userSelectedTab === 'keymap' || userSelectedTab === 'setup') {
      return userSelectedTab;
    }
    const normalizedPath = String(pathname || '').replace(/\/+$/, '').toLowerCase();
    if (normalizedPath.endsWith('/setup') || hashSubpath === 'setup') {
      return 'setup';
    }
    if (accessibilityGranted === false) {
      return 'setup';
    }
    return 'keymap';
  }

  function parseToolPayload(raw) {
    if (!raw || typeof raw !== 'object') return {};
    if (Array.isArray(raw.content) && raw.content.length > 0) {
      const first = raw.content[0];
      if (first && typeof first.text === 'string') {
        try {
          return JSON.parse(first.text);
        } catch (_err) {
          return { message: first.text };
        }
      }
    }
    return raw;
  }

  function draftFromAction(action) {
    const kind = actionKindOf(action) || 'type';
    if (kind === 'type') {
      return {
        kind: 'type',
        label: action && action.label ? String(action.label) : '',
        type: action && typeof action.type === 'string' ? action.type : '',
        run: [''],
        script: '',
      };
    }
    if (kind === 'run') {
      return {
        kind: 'run',
        label: action && action.label ? String(action.label) : '',
        type: '',
        run: Array.isArray(action.run) && action.run.length > 0 ? action.run.map(String) : [''],
        script: '',
      };
    }
    return {
      kind: 'script',
      label: action && action.label ? String(action.label) : '',
      type: '',
      run: [''],
      script: action && typeof action.script === 'string' ? action.script : '',
    };
  }

  function badgeStateFromStatus(state) {
    if (!state.online) return 'alert';
    if (state.status && state.status.config_warning) return 'alert';
    if (state.permissions && state.permissions.accessibility !== 'granted') return 'working';
    if (state.profile && state.profile.enabled === false) return 'sleeping';
    return 'happy';
  }

  function createApp({ win, doc, ui }) {
    const { subpath: initialHashSubpath } = hydrateFragmentToken(win, ui);

    const state = {
      online: false,
      loading: false,
      activeTab: resolveInitialTab({
        pathname: win && win.location ? win.location.pathname : '/macros',
        hashSubpath: initialHashSubpath,
        accessibilityGranted: true,
        userSelectedTab: null,
      }),
      userSelectedTab: null,
      selectedSlot: 'f16',
      draft: draftFromAction(null),
      status: null,
      profile: {
        keypad_profile: 'owo-pad',
        hop_hotkey: 'F13',
        enabled: true,
        mux_probe_timeout_ms: 500,
        fallback_terminals: ['ghostty', 'iterm2'],
      },
      actions: {},
      permissions: {
        bundle_id: 'dev.constdecimalserrno.owo-macros',
        accessibility: 'not_granted',
        automation: {},
      },
      bannerError: null,
      editorError: null,
      hopError: null,
    };

    let productBadge = null;

    function el(tag, className, text) {
      const node = doc.createElement(tag);
      if (className) node.className = className;
      if (text !== undefined && text !== null) node.textContent = String(text);
      return node;
    }

    function syncSelectedSlotToProfile() {
      const activeSlots = slotsForProfile(state.profile.keypad_profile);
      if (!activeSlots.includes(state.selectedSlot)) {
        state.selectedSlot = activeSlots[0] || 'f16';
      }
      state.draft = draftFromAction(state.actions[state.selectedSlot]);
      state.editorError = null;
    }

    async function invokeTool(tool, args, { diffPreview } = {}) {
      const raw = await ui.call(`/api/svc/macros/${tool}`, args || {});
      const payload = parseToolPayload(raw);

      const needsApproval =
        payload &&
        (payload.approval_required === true ||
          payload.status === 'prompt_user_required' ||
          payload.status === 'approval_required');

      if (!needsApproval) {
        return { ok: true, payload };
      }

      const card = payload.approval && typeof payload.approval === 'object' ? payload.approval : payload;
      const approvalId = card.id || card.approval_id;
      if (!approvalId) {
        return { ok: false, error: `Malformed approval response for ${tool}: missing approval_id.` };
      }
      const diffLines = Array.isArray(card.diff_lines)
        ? card.diff_lines
        : Array.isArray(diffPreview)
          ? diffPreview
          : [card.args_summary || JSON.stringify(args || {})];

      const hostEl = doc.getElementById('macros-approval-host') || doc.body;
      const approved =
        typeof ui.confirmApproval === 'function'
          ? await ui.confirmApproval({
              title: card.title || `Approve owo_macros_${tool}`,
              badge: card.badge || 'prompt-user',
              summary: card.summary || `Confirm ${tool} mutation on ~/.config/owo/macros.toml`,
              scope: card.scope || '~/.config/owo/macros.toml',
              diffLines,
              danger: Boolean(card.danger || tool === 'run_action' || tool === 'remove_action'),
              modal: true,
              container: hostEl,
            })
          : false;

      await ui.call('/api/approve/confirm', {
        id: approvalId,
        decision: approved ? 'approve' : 'deny',
      });

      if (!approved) {
        if (typeof ui.toast === 'function') {
          ui.toast(`Cancelled ${tool}`, 'warn');
        }
        return { ok: false, cancelled: true };
      }

      return { ok: true, approved: true, payload };
    }

    function updateChrome() {
      const pill = doc.getElementById('macros-status-pill');
      const liveState = badgeStateFromStatus(state);
      if (pill) {
        pill.className = `owo-pill owo-pill--${liveState}`;
        if (!state.online) {
          pill.textContent = 'Offline';
        } else if (state.permissions.accessibility !== 'granted') {
          pill.textContent = 'TCC Needed';
        } else if (state.profile.enabled === false) {
          pill.textContent = 'Paused';
        } else {
          pill.textContent = 'Active';
        }
      }
      if (productBadge && typeof productBadge.setState === 'function') {
        productBadge.setState(liveState);
      }
      const tabKeymap = doc.getElementById('tab-keymap');
      const tabSetup = doc.getElementById('tab-setup');
      if (tabKeymap) {
        tabKeymap.classList.toggle('is-active', state.activeTab === 'keymap');
        tabKeymap.setAttribute('aria-selected', state.activeTab === 'keymap' ? 'true' : 'false');
      }
      if (tabSetup) {
        tabSetup.classList.toggle('is-active', state.activeTab === 'setup');
        tabSetup.setAttribute('aria-selected', state.activeTab === 'setup' ? 'true' : 'false');
      }
      const refreshBtn = doc.getElementById('macros-refresh-btn');
      if (refreshBtn) {
        refreshBtn.disabled = state.loading;
      }
      doc.title = state.activeTab === 'setup' ? 'OwO Macros — Setup & Permissions' : 'OwO Macros';
    }

    function isPromptRequiredPayload(payload) {
      return Boolean(
        payload &&
          (payload.approval_required === true ||
            payload.status === 'prompt_user_required' ||
            payload.status === 'approval_required')
      );
    }

    async function refresh() {
      state.loading = true;
      state.bannerError = null;
      updateChrome();
      try {
        const [statusRaw, profileRaw, actionsRaw, permRaw] = await Promise.all([
          ui.call('/api/svc/macros/get_status', {}),
          ui.call('/api/svc/macros/get_profile', {}),
          ui.call('/api/svc/macros/list_actions', {}),
          ui.call('/api/svc/macros/permission_status', {}),
        ]);
        const statusPayload = parseToolPayload(statusRaw);
        const prof = parseToolPayload(profileRaw);
        const act = parseToolPayload(actionsRaw);
        const perm = parseToolPayload(permRaw);

        if (
          isPromptRequiredPayload(statusPayload) ||
          isPromptRequiredPayload(prof) ||
          isPromptRequiredPayload(act) ||
          isPromptRequiredPayload(perm)
        ) {
          state.online = false;
          state.bannerError =
            'OwO Macros policy tier is set to prompt-user in ~/.config/owo/mcp-policy.toml. Approve pending cards in owo ui approve or set services.macros.mode = "allow" for live reads.';
          return;
        }

        state.status = statusPayload;
        state.profile = {
          keypad_profile: prof.keypad_profile || 'owo-pad',
          hop_hotkey: prof.hop_hotkey || 'F13',
          enabled: prof.enabled !== false,
          mux_probe_timeout_ms: Number.isInteger(prof.mux_probe_timeout_ms) ? prof.mux_probe_timeout_ms : 500,
          fallback_terminals: Array.isArray(prof.fallback_terminals) ? prof.fallback_terminals : ['ghostty', 'iterm2'],
        };
        state.actions = act.actions && typeof act.actions === 'object' ? act.actions : {};
        state.permissions = {
          bundle_id: perm.bundle_id || 'dev.constdecimalserrno.owo-macros',
          accessibility: perm.accessibility || 'not_granted',
          automation: perm.automation && typeof perm.automation === 'object' ? perm.automation : {},
        };
        state.online = true;
        state.activeTab = resolveInitialTab({
          pathname: win && win.location ? win.location.pathname : '/macros',
          hashSubpath: initialHashSubpath,
          accessibilityGranted: state.permissions.accessibility === 'granted',
          userSelectedTab: state.userSelectedTab,
        });
        syncSelectedSlotToProfile();
      } catch (err) {
        state.online = false;
        state.bannerError = err && err.message ? err.message : 'Unable to reach OwO Macros daemon socket.';
      } finally {
        state.loading = false;
        updateChrome();
        render();
      }
    }

    const actions = {
      async setProfile(nextProfile) {
        state.bannerError = null;
        try {
          const res = await invokeTool('set_profile', { keypad_profile: nextProfile }, {
            diffPreview: [
              `- keypad_profile = "${state.profile.keypad_profile}"`,
              `+ keypad_profile = "${nextProfile}"`,
            ],
          });
          if (!res.ok) return res;
          state.profile.keypad_profile = nextProfile;
          syncSelectedSlotToProfile();
          if (typeof ui.toast === 'function') ui.toast(`Switched profile to ${nextProfile}`, 'ok');
          await refresh();
          return { ok: true };
        } catch (err) {
          state.bannerError = err && err.message ? err.message : 'Failed to switch profile.';
          render();
          return { ok: false, error: state.bannerError };
        }
      },

      async saveAction(slot, draft) {
        state.editorError = null;
        const validated = validateAndSerializeSlotAction(slot, draft);
        if (!validated.ok) {
          state.editorError = validated.error;
          render();
          return validated;
        }
        try {
          const res = await invokeTool('set_action', validated.payload, {
            diffPreview: [`+ [macros.actions.${slot}] ${JSON.stringify(validated.payload)}`],
          });
          if (!res.ok) return res;
          if (typeof ui.toast === 'function') ui.toast(`Saved macro ${slot}`, 'ok');
          await refresh();
          return { ok: true };
        } catch (err) {
          state.editorError = err && err.message ? err.message : 'Failed to save macro action.';
          render();
          return { ok: false, error: state.editorError };
        }
      },

      async removeAction(slot) {
        state.editorError = null;
        try {
          const res = await invokeTool('remove_action', { slot }, {
            diffPreview: [`- [macros.actions.${slot}]`],
          });
          if (!res.ok) return res;
          if (typeof ui.toast === 'function') ui.toast(`Cleared macro ${slot}`, 'ok');
          await refresh();
          return { ok: true };
        } catch (err) {
          state.editorError = err && err.message ? err.message : 'Failed to clear macro action.';
          render();
          return { ok: false, error: state.editorError };
        }
      },

      async runAction(slot) {
        state.editorError = null;
        try {
          const res = await invokeTool('run_action', { slot }, {
            diffPreview: [`! execute macro ${slot}`],
          });
          if (!res.ok) return res;
          if (typeof ui.toast === 'function') ui.toast(`Executed macro ${slot}`, 'ok');
          return { ok: true };
        } catch (err) {
          state.editorError = err && err.message ? err.message : 'Failed to execute macro action.';
          render();
          return { ok: false, error: state.editorError };
        }
      },

      async setHopHotkey(hotkey) {
        state.hopError = null;
        try {
          const res = await invokeTool('set_hop_hotkey', { hop_hotkey: hotkey }, {
            diffPreview: [
              `- hop_hotkey = "${state.profile.hop_hotkey}"`,
              `+ hop_hotkey = "${hotkey}"`,
            ],
          });
          if (!res.ok) return res;
          if (typeof ui.toast === 'function') ui.toast(`Hop hotkey set to ${hotkey}`, 'ok');
          await refresh();
          return { ok: true };
        } catch (err) {
          state.hopError = err && err.message ? err.message : 'Failed to update hop hotkey.';
          render();
          return { ok: false, error: state.hopError };
        }
      },

      async setEnabled(enabled) {
        state.hopError = null;
        try {
          const res = await invokeTool('set_enabled', { enabled: Boolean(enabled) }, {
            diffPreview: [
              `- enabled = ${state.profile.enabled}`,
              `+ enabled = ${Boolean(enabled)}`,
            ],
          });
          if (!res.ok) return res;
          if (typeof ui.toast === 'function') ui.toast(enabled ? 'Hotkeys enabled' : 'Hotkeys paused', 'ok');
          await refresh();
          return { ok: true };
        } catch (err) {
          state.hopError = err && err.message ? err.message : 'Failed to update enabled state.';
          render();
          return { ok: false, error: state.hopError };
        }
      },

      async setHopSettings(draft) {
        state.hopError = null;
        const validated = validateHopSettings(draft);
        if (!validated.ok) {
          state.hopError = validated.error;
          render();
          return validated;
        }
        try {
          const res = await invokeTool('set_hop_settings', validated.payload);
          if (!res.ok) return res;
          if (typeof ui.toast === 'function') ui.toast('Saved F13 Hop routing settings', 'ok');
          await refresh();
          return { ok: true };
        } catch (err) {
          state.hopError = err && err.message ? err.message : 'Failed to save hop settings.';
          render();
          return { ok: false, error: state.hopError };
        }
      },

      async requestPermission(permission, targetBundleId) {
        try {
          const args = targetBundleId ? { permission, target_bundle_id: targetBundleId } : { permission };
          const res = await invokeTool('request_permission', args);
          if (!res.ok) return res;
          if (typeof ui.toast === 'function') ui.toast(`Requested ${permission} permission`, 'ok');
          await refresh();
          return { ok: true };
        } catch (err) {
          state.bannerError = err && err.message ? err.message : 'Failed to request permission.';
          render();
          return { ok: false, error: state.bannerError };
        }
      },

      async openPermissionSettings(permission) {
        try {
          const res = await invokeTool('open_permission_settings', { permission });
          if (!res.ok) return res;
          if (typeof ui.toast === 'function') ui.toast(`Opened macOS ${permission} settings`, 'ok');
          return { ok: true };
        } catch (err) {
          state.bannerError = err && err.message ? err.message : 'Failed to open System Settings.';
          render();
          return { ok: false, error: state.bannerError };
        }
      },
    };

    function renderCard1Keypad() {
      const card = el('section', 'owo-card');
      const header = el('div', 'owo-card-header');
      const titleWrap = el('div');
      titleWrap.appendChild(el('h2', null, 'Keypad Profile & Visual Keymap'));
      titleWrap.appendChild(el('p', 'owo-muted', 'Select your keypad preset and click any keycap to edit its action.'));
      header.appendChild(titleWrap);

      const seg = el('div', 'owo-segmented');
      seg.setAttribute('role', 'group');
      seg.setAttribute('aria-label', 'Keypad profile');
      for (const opt of PROFILE_OPTIONS) {
        const btn = el('button', 'owo-segment', opt.label);
        btn.type = 'button';
        const active = state.profile.keypad_profile === opt.id;
        btn.classList.toggle('is-active', active);
        btn.setAttribute('aria-pressed', active ? 'true' : 'false');
        btn.addEventListener('click', () => {
          if (!active) actions.setProfile(opt.id);
        });
        seg.appendChild(btn);
      }
      header.appendChild(seg);
      card.appendChild(header);

      const body = el('div', 'owo-card-body');
      const { activeSlots, inactiveBindings } = splitActiveAndInactiveBindings(
        state.profile.keypad_profile,
        state.actions
      );

      const grid = el('div', `owo-keypad-grid owo-keypad-grid--${state.profile.keypad_profile}`);
      for (const slot of activeSlots) {
        const action = state.actions[slot];
        const kind = actionKindOf(action);
        const tile = el('button', 'owo-keycap-tile');
        tile.type = 'button';
        tile.setAttribute('data-slot', slot);
        if (state.selectedSlot === slot) tile.classList.add('is-selected');

        const top = el('div', 'owo-keycap-tile-top');
        top.appendChild(el('kbd', 'owo-kbd', SLOT_KEY_LABELS[slot] || slot));
        const tag = el('span', `owo-kind-tag owo-kind-tag--${kind || 'empty'}`, kind ? kind.toUpperCase() : 'EMPTY');
        top.appendChild(tag);
        tile.appendChild(top);

        tile.appendChild(el('div', 'owo-keycap-label', action && action.label ? action.label : slot));
        tile.appendChild(el('div', 'owo-keycap-summary', summarizeAction(action)));
        tile.appendChild(el('div', 'owo-keycap-slot-id', slot));

        tile.addEventListener('click', () => {
          state.selectedSlot = slot;
          state.draft = draftFromAction(state.actions[slot]);
          state.editorError = null;
          render();
        });
        grid.appendChild(tile);
      }
      body.appendChild(grid);

      if (inactiveBindings.length > 0) {
        const details = el('details', 'macros-inactive-disclosure');
        details.appendChild(
          el('summary', null, `Inactive bindings (other profile): ${inactiveBindings.length} preserved`)
        );
        const list = el('div', 'macros-inactive-list');
        for (const item of inactiveBindings) {
          const row = el('div', 'macros-inactive-row');
          const left = el('div', 'owo-row');
          left.appendChild(el('kbd', 'owo-kbd', SLOT_KEY_LABELS[item.slot] || item.slot));
          left.appendChild(el('span', 'owo-mono', item.slot));
          left.appendChild(el('span', 'owo-muted', item.action.label || summarizeAction(item.action)));
          row.appendChild(left);
          const kind = actionKindOf(item.action);
          row.appendChild(el('span', `owo-kind-tag owo-kind-tag--${kind || 'empty'}`, (kind || 'empty').toUpperCase()));
          list.appendChild(row);
        }
        details.appendChild(list);
        body.appendChild(details);
      }

      card.appendChild(body);
      return card;
    }

    function renderCard2Editor() {
      const card = el('section', 'owo-card');
      const slot = state.selectedSlot;
      const existing = state.actions[slot];

      const header = el('div', 'owo-card-header');
      const titleWrap = el('div');
      titleWrap.appendChild(el('h2', null, `Macro Slot Action Editor — ${slot}`));
      titleWrap.appendChild(
        el('p', 'owo-muted', `Bound to ${SLOT_KEY_LABELS[slot] || slot}. Each slot uses exactly one action kind (oneOf).`)
      );
      header.appendChild(titleWrap);
      header.appendChild(el('kbd', 'owo-kbd', SLOT_KEY_LABELS[slot] || slot));
      card.appendChild(header);

      const body = el('div', 'owo-card-body owo-stack');

      if (state.editorError) {
        body.appendChild(el('div', 'owo-banner owo-banner--error', state.editorError));
      }

      // Label input
      const labelField = el('div', 'owo-field');
      const labelEl = el('label', 'owo-label', 'Label (optional, 1–64 chars)');
      labelEl.setAttribute('for', 'macros-slot-label');
      const labelInput = el('input', 'owo-input');
      labelInput.id = 'macros-slot-label';
      labelInput.type = 'text';
      labelInput.setAttribute('maxlength', '64');
      labelInput.value = state.draft.label || '';
      labelInput.addEventListener('input', (ev) => {
        state.draft.label = ev.target.value;
      });
      labelField.appendChild(labelEl);
      labelField.appendChild(labelInput);
      body.appendChild(labelField);

      // 3-way structural oneOf segmented kind selector
      const kindField = el('div', 'owo-field');
      kindField.appendChild(el('span', 'owo-label', 'Action Kind (exactly one)'));
      const kindSeg = el('div', 'owo-segmented');
      for (const item of [
        { id: 'type', label: 'Type Text' },
        { id: 'run', label: 'Run Command' },
        { id: 'script', label: 'User Script' },
      ]) {
        const btn = el('button', 'owo-segment', item.label);
        btn.type = 'button';
        const active = state.draft.kind === item.id;
        btn.classList.toggle('is-active', active);
        btn.setAttribute('aria-pressed', active ? 'true' : 'false');
        btn.addEventListener('click', () => {
          state.draft.kind = item.id;
          state.editorError = null;
          render();
        });
        kindSeg.appendChild(btn);
      }
      kindField.appendChild(kindSeg);
      body.appendChild(kindField);

      // Kind-specific fields
      if (state.draft.kind === 'type') {
        const f = el('div', 'owo-field');
        const counterRow = el('div', 'macros-counter-row');
        const lbl = el('label', 'owo-label', 'Literal text to type');
        lbl.setAttribute('for', 'macros-type-input');
        const len = (state.draft.type || '').length;
        const counter = el('span', `macros-char-counter${len > 1024 ? ' is-over' : ''}`, `${len} / 1024`);
        counter.id = 'macros-type-counter';
        counterRow.appendChild(lbl);
        counterRow.appendChild(counter);

        const ta = el('textarea', 'owo-textarea owo-textarea--mono');
        ta.id = 'macros-type-input';
        ta.value = state.draft.type || '';
        ta.addEventListener('input', (ev) => {
          state.draft.type = ev.target.value;
          const cur = state.draft.type.length;
          counter.textContent = `${cur} / 1024`;
          counter.classList.toggle('is-over', cur > 1024);
        });
        f.appendChild(counterRow);
        f.appendChild(ta);
        body.appendChild(f);
      } else if (state.draft.kind === 'run') {
        const f = el('div', 'owo-field');
        f.appendChild(el('span', 'owo-label', 'Command argv (1–32 arguments, executed directly via execve — no shell)'));
        const list = el('div', 'owo-argv-list');
        const argv = Array.isArray(state.draft.run) && state.draft.run.length > 0 ? state.draft.run : [''];
        state.draft.run = argv;

        argv.forEach((argVal, idx) => {
          const row = el('div', 'owo-argv-row');
          row.appendChild(el('span', 'owo-argv-index', `[${idx}]`));
          const input = el('input', 'owo-input owo-mono');
          input.type = 'text';
          input.value = argVal;
          input.setAttribute('placeholder', idx === 0 ? '/usr/bin/open' : 'argument');
          input.addEventListener('input', (ev) => {
            state.draft.run[idx] = ev.target.value;
          });
          row.appendChild(input);

          const delBtn = el('button', 'owo-btn owo-btn-sm owo-btn-icon', '×');
          delBtn.type = 'button';
          delBtn.setAttribute('aria-label', `Remove argument ${idx}`);
          delBtn.disabled = argv.length <= 1;
          delBtn.addEventListener('click', () => {
            state.draft.run.splice(idx, 1);
            render();
          });
          row.appendChild(delBtn);
          list.appendChild(row);
        });

        const addBtn = el('button', 'owo-btn owo-btn-sm', '+ Add arg');
        addBtn.type = 'button';
        addBtn.disabled = argv.length >= 32;
        addBtn.addEventListener('click', () => {
          if (state.draft.run.length < 32) {
            state.draft.run.push('');
            render();
          }
        });

        f.appendChild(list);
        f.appendChild(addBtn);
        body.appendChild(f);
      } else {
        const f = el('div', 'owo-field');
        const lbl = el('label', 'owo-label', 'User-owned executable script path (1–512 chars; rejects .. & symlinks)');
        lbl.setAttribute('for', 'macros-script-input');
        const input = el('input', 'owo-input owo-mono');
        input.id = 'macros-script-input';
        input.type = 'text';
        input.value = state.draft.script || '';
        input.setAttribute('placeholder', '~/.config/owo/scripts/my-macro.sh');
        input.addEventListener('input', (ev) => {
          state.draft.script = ev.target.value;
        });
        f.appendChild(lbl);
        f.appendChild(input);
        body.appendChild(f);
      }

      card.appendChild(body);

      const footer = el('div', 'owo-card-footer');
      const actionsBar = el('div', 'macros-card-actions');
      const leftGroup = el('div', 'macros-card-actions-group');
      const saveBtn = el('button', 'owo-btn owo-btn-primary owo-btn-sm', 'Save Slot');
      saveBtn.type = 'button';
      saveBtn.addEventListener('click', () => actions.saveAction(slot, state.draft));

      const runBtn = el('button', 'owo-btn owo-btn-sm', 'Test Run');
      runBtn.type = 'button';
      runBtn.disabled = !existing;
      runBtn.addEventListener('click', () => actions.runAction(slot));

      leftGroup.appendChild(saveBtn);
      leftGroup.appendChild(runBtn);

      const clearBtn = el('button', 'owo-btn owo-btn-danger owo-btn-sm', 'Clear');
      clearBtn.type = 'button';
      clearBtn.disabled = !existing;
      clearBtn.addEventListener('click', () => actions.removeAction(slot));

      actionsBar.appendChild(leftGroup);
      actionsBar.appendChild(clearBtn);
      footer.appendChild(actionsBar);
      card.appendChild(footer);

      return card;
    }

    function renderCard3Hop() {
      const card = el('section', 'owo-card');
      const header = el('div', 'owo-card-header');
      const titleWrap = el('div');
      titleWrap.appendChild(el('h2', null, 'F13 Hop Routing'));
      titleWrap.appendChild(
        el('p', 'owo-muted', 'Probes OwO Mux first within the bounded timeout, then falls back across terminals.')
      );
      header.appendChild(titleWrap);
      card.appendChild(header);

      const body = el('div', 'owo-card-body owo-stack');
      if (state.hopError) {
        body.appendChild(el('div', 'owo-banner owo-banner--error', state.hopError));
      }

      const grid = el('div', 'owo-form-grid');

      // Enabled toggle
      const enabledField = el('div', 'owo-field');
      enabledField.appendChild(el('span', 'owo-label', 'Global Hotkeys'));
      const toggleRow = el('label', 'macros-toggle-row');
      toggleRow.appendChild(el('span', null, state.profile.enabled ? 'Enabled' : 'Paused'));
      const toggleInput = el('input', 'macros-toggle-input');
      toggleInput.type = 'checkbox';
      toggleInput.checked = Boolean(state.profile.enabled);
      toggleInput.addEventListener('change', (ev) => {
        actions.setEnabled(ev.target.checked);
      });
      toggleRow.appendChild(toggleInput);
      enabledField.appendChild(toggleRow);
      grid.appendChild(enabledField);

      // Hop hotkey select + inline collision pill
      const hopField = el('div', 'owo-field');
      const hopLbl = el('label', 'owo-label', 'Hop Hotkey (F1–F20)');
      hopLbl.setAttribute('for', 'macros-hop-select');
      const hopSelect = el('select', 'owo-select');
      hopSelect.id = 'macros-hop-select';
      for (const fk of FUNCTION_KEYS) {
        const opt = el('option', null, fk);
        opt.value = fk;
        hopSelect.appendChild(opt);
      }
      hopSelect.value = state.profile.hop_hotkey || 'F13';
      hopSelect.addEventListener('change', (ev) => {
        actions.setHopHotkey(ev.target.value);
      });
      hopField.appendChild(hopLbl);
      hopField.appendChild(hopSelect);

      const collision = detectHopCollision(
        state.profile.hop_hotkey,
        state.profile.keypad_profile
      );
      if (collision.collides) {
        const warn = el(
          'span',
          'owo-pill owo-pill--alert macros-inline-warn',
          `Collides with active slot: ${collision.conflictingSlots.join(', ')}`
        );
        hopField.appendChild(warn);
      }
      grid.appendChild(hopField);

      // mux_probe_timeout_ms
      const timeoutField = el('div', 'owo-field');
      const timeoutLbl = el('label', 'owo-label', 'OwO Mux Probe Timeout (50–2000 ms)');
      timeoutLbl.setAttribute('for', 'macros-probe-timeout');
      const timeoutInput = el('input', 'owo-input owo-mono');
      timeoutInput.id = 'macros-probe-timeout';
      timeoutInput.type = 'number';
      timeoutInput.setAttribute('min', '50');
      timeoutInput.setAttribute('max', '2000');
      timeoutInput.setAttribute('step', '50');
      timeoutInput.value = String(state.profile.mux_probe_timeout_ms ?? 500);
      timeoutInput.addEventListener('change', (ev) => {
        const val = Number.parseInt(ev.target.value, 10);
        actions.setHopSettings({ mux_probe_timeout_ms: val });
      });
      timeoutField.appendChild(timeoutLbl);
      timeoutField.appendChild(timeoutInput);
      grid.appendChild(timeoutField);

      // Reorderable fallback_terminals
      const termField = el('div', 'owo-field owo-form-grid-full');
      termField.appendChild(el('span', 'owo-label', 'Fallback Terminals Priority Order'));
      const termList = el('div', 'owo-terminal-list');
      const currentOrder = Array.isArray(state.profile.fallback_terminals)
        ? state.profile.fallback_terminals
        : [];
      const activeSet = new Set(currentOrder);
      const displayList = [
        ...currentOrder,
        ...ALL_FALLBACK_TERMINALS.filter((t) => !activeSet.has(t)),
      ];

      displayList.forEach((term) => {
        const idx = currentOrder.indexOf(term);
        const isEnabled = idx >= 0;
        const row = el('div', 'owo-terminal-row');
        const left = el('label', 'owo-terminal-label');
        const cb = el('input', 'macros-toggle-input');
        cb.type = 'checkbox';
        cb.checked = isEnabled;
        cb.addEventListener('change', (ev) => {
          const next = ev.target.checked
            ? [...currentOrder, term]
            : currentOrder.filter((x) => x !== term);
          actions.setHopSettings({ fallback_terminals: next });
        });
        left.appendChild(cb);
        left.appendChild(el('span', null, TERMINAL_LABELS[term] || term));
        left.appendChild(el('span', 'owo-mono owo-muted', term));
        row.appendChild(left);

        const ctrls = el('div', 'owo-terminal-controls');
        const upBtn = el('button', 'owo-btn owo-btn-sm owo-btn-icon', '↑');
        upBtn.type = 'button';
        upBtn.setAttribute('aria-label', `Move ${term} up`);
        upBtn.disabled = !isEnabled || idx === 0;
        upBtn.addEventListener('click', () => {
          const next = [...currentOrder];
          [next[idx - 1], next[idx]] = [next[idx], next[idx - 1]];
          actions.setHopSettings({ fallback_terminals: next });
        });

        const downBtn = el('button', 'owo-btn owo-btn-sm owo-btn-icon', '↓');
        downBtn.type = 'button';
        downBtn.setAttribute('aria-label', `Move ${term} down`);
        downBtn.disabled = !isEnabled || idx === currentOrder.length - 1;
        downBtn.addEventListener('click', () => {
          const next = [...currentOrder];
          [next[idx], next[idx + 1]] = [next[idx + 1], next[idx]];
          actions.setHopSettings({ fallback_terminals: next });
        });

        ctrls.appendChild(upBtn);
        ctrls.appendChild(downBtn);
        row.appendChild(ctrls);
        termList.appendChild(row);
      });

      termField.appendChild(termList);
      grid.appendChild(termField);

      body.appendChild(grid);
      card.appendChild(body);
      return card;
    }

    function renderCard4PermissionsAndHealth() {
      const card = el('section', 'owo-card');
      const header = el('div', 'owo-card-header');
      const titleWrap = el('div');
      titleWrap.appendChild(el('h2', null, 'macOS Permissions (TCC) & Daemon Health'));
      titleWrap.appendChild(
        el('p', 'owo-muted', 'Accessibility & Automation grants are raised in-process by OwO Macros.app.')
      );
      header.appendChild(titleWrap);
      card.appendChild(header);

      const body = el('div', 'owo-card-body owo-stack');

      // Accessibility row
      const axGranted = state.permissions.accessibility === 'granted';
      const axRow = el('div', 'macros-tcc-row');
      const axInfo = el('div', 'macros-tcc-info');
      axInfo.appendChild(el('strong', null, 'Accessibility (Typing Macros & Window Focus)'));
      axInfo.appendChild(el('span', 'owo-mono owo-muted', state.permissions.bundle_id));
      axRow.appendChild(axInfo);

      const axActions = el('div', 'macros-tcc-actions');
      axActions.appendChild(
        el('span', `owo-pill owo-pill--${axGranted ? 'happy' : 'alert'}`, axGranted ? 'Granted' : 'Missing')
      );
      const axReqBtn = el('button', 'owo-btn owo-btn-primary owo-btn-sm', 'Request Accessibility');
      axReqBtn.type = 'button';
      axReqBtn.addEventListener('click', () => actions.requestPermission('accessibility'));
      const axOpenBtn = el('button', 'owo-btn owo-btn-sm', 'Open Settings');
      axOpenBtn.type = 'button';
      axOpenBtn.addEventListener('click', () => actions.openPermissionSettings('accessibility'));
      axActions.appendChild(axReqBtn);
      axActions.appendChild(axOpenBtn);
      axRow.appendChild(axActions);
      body.appendChild(axRow);

      // Automation rows for fallback terminals
      for (const term of ALL_FALLBACK_TERMINALS) {
        const bundleId = TERMINAL_BUNDLES[term];
        const statusVal = String(state.permissions.automation[bundleId] || 'not_determined');
        const pillState = statusVal === 'granted' ? 'happy' : statusVal === 'denied' ? 'alert' : 'idle';
        const row = el('div', 'macros-tcc-row');
        const info = el('div', 'macros-tcc-info');
        info.appendChild(el('strong', null, `Automation — ${TERMINAL_LABELS[term]}`));
        info.appendChild(el('span', 'owo-mono owo-muted', bundleId));
        row.appendChild(info);

        const acts = el('div', 'macros-tcc-actions');
        acts.appendChild(el('span', `owo-pill owo-pill--${pillState}`, statusVal));
        const reqBtn = el('button', 'owo-btn owo-btn-sm', 'Request');
        reqBtn.type = 'button';
        reqBtn.addEventListener('click', () => actions.requestPermission('automation', bundleId));
        const openBtn = el('button', 'owo-btn owo-btn-sm', 'Open Settings');
        openBtn.type = 'button';
        openBtn.addEventListener('click', () => actions.openPermissionSettings('automation'));
        acts.appendChild(reqBtn);
        acts.appendChild(openBtn);
        row.appendChild(acts);
        body.appendChild(row);
      }

      // Daemon health & 0600 AF_UNIX socket telemetry
      const kv = el('div', 'owo-kv-list');
      const st = state.status || {};
      const rows = [
        ['Daemon Socket (0600)', st.socket_path || '~/Library/Application Support/owo/macros/control.sock'],
        ['Config File (0600)', st.config_path || '~/.config/owo/macros.toml'],
        ['Policy Tier', st.policy_tier || 'allow'],
        ['Registered Hotkeys', st.registered_hotkey_count !== undefined ? String(st.registered_hotkey_count) : '—'],
        ['Version / PID', st.version ? `${st.version} (pid ${st.pid || '—'})` : 'Offline'],
      ];
      for (const [k, v] of rows) {
        const r = el('div', 'owo-kv-row');
        r.appendChild(el('span', 'owo-kv-key', k));
        r.appendChild(el('span', 'owo-kv-val owo-mono', v));
        kv.appendChild(r);
      }
      body.appendChild(kv);

      card.appendChild(body);
      return card;
    }

    function render() {
      const main = doc.getElementById('macros-main');
      if (!main) return;
      const stack = el('div', 'owo-stack');

      if (state.bannerError) {
        stack.appendChild(el('div', 'owo-banner owo-banner--error', state.bannerError));
      }
      if (state.status && state.status.config_warning) {
        stack.appendChild(el('div', 'owo-banner owo-banner--warn', state.status.config_warning));
      }

      if (state.activeTab === 'setup') {
        stack.appendChild(renderCard4PermissionsAndHealth());
      } else {
        stack.appendChild(renderCard1Keypad());
        stack.appendChild(renderCard2Editor());
        stack.appendChild(renderCard3Hop());
      }

      main.replaceChildren(stack);
    }

    async function init() {
      const topbarActions = doc.querySelector('.owo-topbar-actions');
      if (topbarActions && typeof ui.mountProductBadge === 'function') {
        productBadge = ui.mountProductBadge({
          slug: 'owo-macros',
          name: 'OwO Macros',
          state: 'idle',
          iconBase: '/macros/icons',
          container: topbarActions,
        });
      }

      const themeSelect = doc.getElementById('macros-theme-select');
      if (themeSelect) {
        if (typeof ui.getTheme === 'function') {
          themeSelect.value = ui.getTheme();
        }
        themeSelect.addEventListener('change', async (ev) => {
          const preset = ev.target.value;
          if (typeof ui.applyTheme === 'function') ui.applyTheme(preset);
          try {
            await ui.call('/api/theme', { preset });
          } catch (_err) {
            // Theme already applied locally; ignore if loopback proxy declines.
          }
        });
      }

      const refreshBtn = doc.getElementById('macros-refresh-btn');
      if (refreshBtn) {
        refreshBtn.addEventListener('click', () => refresh());
      }

      const tabKeymap = doc.getElementById('tab-keymap');
      const tabSetup = doc.getElementById('tab-setup');
      if (tabKeymap) {
        tabKeymap.addEventListener('click', () => {
          state.userSelectedTab = 'keymap';
          state.activeTab = 'keymap';
          updateChrome();
          render();
        });
      }
      if (tabSetup) {
        tabSetup.addEventListener('click', () => {
          state.userSelectedTab = 'setup';
          state.activeTab = 'setup';
          updateChrome();
          render();
        });
      }

      updateChrome();
      await refresh();
    }

    return {
      init,
      refresh,
      render,
      actions,
      getState: () => ({ ...state }),
    };
  }

  const exportsObj = Object.freeze({
    PROFILE_SLOTS,
    SLOT_KEY_LABELS,
    slotsForProfile,
    splitActiveAndInactiveBindings,
    detectHopCollision,
    actionKindOf,
    validateScriptPath,
    validateAndSerializeSlotAction,
    validateHopSettings,
    hydrateFragmentToken,
    resolveInitialTab,
    parseToolPayload,
    createApp,
  });

  if (root && typeof root === 'object') {
    root.OwOMacrosUI = exportsObj;
  }

  if (typeof document !== 'undefined' && typeof window !== 'undefined' && window.OwOUI) {
    const start = () => {
      const app = createApp({ win: window, doc: document, ui: window.OwOUI });
      app.init();
    };
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', start);
    } else {
      start();
    }
  }
})(typeof globalThis !== 'undefined' ? globalThis : window);
