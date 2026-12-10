/* OwO Macros interactive component surface controller.
 * Strict-CSP compliant: zero innerHTML, zero eval, zero external network calls.
 * Talks exclusively to same-origin owo-control endpoints (/api/svc/macros/*, /api/approve/confirm, /api/theme). */
(function bootOwOMacrosUI() {
  'use strict';

  const core = window.OwOMacrosCore;
  const ui = window.OwOUI;
  const TOKEN_STORAGE_KEY = 'owo_ui_session_token';
  const THEME_STORAGE_KEY = 'owo_theme_preset';

  const state = {
    tab: 'keymap',
    tabPinnedByUser: false,
    reachable: false,
    status: null,
    profile: 'owo-pad',
    hopHotkey: 'F13',
    enabled: true,
    muxProbeTimeoutMs: 500,
    fallbackTerminals: ['ghostty', 'iterm2'],
    actions: {},
    permissions: {
      accessibility: 'not_granted',
      automation: {},
    },
    selectedSlot: 'f16',
    editorKind: 'type',
    editorArgv: [''],
    capturingKey: false,
    lastCapturedChord: null,
    lastTestFeedback: null,
    badgeHandle: null,
  };

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) {
      node.className = className;
    }
    if (text !== undefined && text !== null) {
      node.textContent = String(text);
    }
    return node;
  }

  function clearNode(node) {
    while (node.firstChild) {
      node.removeChild(node.firstChild);
    }
  }

  function setBanner(node, message) {
    if (!node) {
      return;
    }
    if (message) {
      node.textContent = String(message);
      node.classList.remove('is-hidden');
    } else {
      node.textContent = '';
      node.classList.add('is-hidden');
    }
  }

  function bootstrapToken() {
    const hash = window.location.hash || '';
    let token = null;
    if (hash.startsWith('#t=')) {
      const parts = /^([0-9a-f]{32,128})(\/[a-z0-9_-]+(?:\/[a-z0-9_-]+)*)?$/i.exec(hash.slice(3).trim());
      if (parts) {
        token = parts[1];
        try {
          window.sessionStorage.setItem(TOKEN_STORAGE_KEY, token);
        } catch (_err) {
          // Restricted storage context.
        }
        try {
          window.history.replaceState(
            null,
            '',
            window.location.pathname + window.location.search + (parts[2] ? `#${parts[2]}` : '')
          );
        } catch (_err) {
          // Restricted history API.
        }
      }
    }
    if (!token) {
      try {
        const stored = window.sessionStorage.getItem(TOKEN_STORAGE_KEY);
        if (stored && /^[0-9a-f]{32,128}$/i.test(stored)) {
          token = stored;
        }
      } catch (_err) {
        // Restricted storage context.
      }
    }
    if (token) {
      try {
        ui.setToken(token);
      } catch (_err) {
        // Fail closed; API calls surface auth errors cleanly.
      }
    }
  }

  function bootstrapTheme() {
    try {
      const stored = window.localStorage.getItem(THEME_STORAGE_KEY);
      if (stored) {
        ui.applyTheme(stored);
      }
    } catch (_err) {
      // Ignore storage errors.
    }
    window.addEventListener('storage', (event) => {
      if (event && event.key === THEME_STORAGE_KEY && event.newValue) {
        ui.applyTheme(event.newValue);
      }
    });
  }

  async function syncThemeFromServer() {
    try {
      const res = await ui.call('/api/theme');
      const preset = res && (res.theme_preset || res.preset || res.active_theme);
      if (typeof preset === 'string' && preset.trim()) {
        ui.applyTheme(preset);
      }
    } catch (_err) {
      // Keep current document theme if /api/theme is unavailable.
    }
  }

  async function callMacrosTool(toolShortName, args) {
    const reply = await ui.call(`/api/svc/macros/${toolShortName}`, args || {});
    const approval = core.extractApprovalRequest(reply);
    if (!approval) {
      return reply;
    }

    const approved = await ui.confirmApproval({
      title: approval.title,
      badge: approval.badge,
      summary: approval.summary,
      scope: approval.scope,
      diffLines: approval.diffLines,
      danger: approval.danger,
      approveLabel: 'Approve & Apply',
      denyLabel: 'Cancel',
      modal: true,
    });

    const decision = approved ? 'approve' : 'deny';
    try {
      await ui.call('/api/approve/confirm', { id: approval.id, decision });
    } catch (err) {
      ui.toast(err.message || 'Approval confirmation failed', 'error');
      return { ok: false, cancelled: !approved, error: err.message };
    }

    if (!approved) {
      ui.toast('Change cancelled; macros.toml left untouched.', 'warn');
      return { ok: false, cancelled: true };
    }

    ui.toast('Approved and applied.', 'ok');
    return { ok: true, approved: true };
  }

  function setActiveTab(nextTab, byUser) {
    state.tab = nextTab === 'setup' ? 'setup' : 'keymap';
    if (byUser) {
      state.tabPinnedByUser = true;
    }
    if (state.tab === 'setup' && state.capturingKey) {
      stopKeyCapture();
    }
    const keymapTab = document.getElementById('tab-keymap');
    const setupTab = document.getElementById('tab-setup');
    const keymapPanel = document.getElementById('panel-keymap');
    const setupPanel = document.getElementById('panel-setup');

    const isSetup = state.tab === 'setup';
    keymapTab.classList.toggle('is-active', !isSetup);
    keymapTab.setAttribute('aria-selected', String(!isSetup));
    setupTab.classList.toggle('is-active', isSetup);
    setupTab.setAttribute('aria-selected', String(isSetup));
    keymapPanel.classList.toggle('is-hidden', isSetup);
    setupPanel.classList.toggle('is-hidden', !isSetup);

    renderBadgeAndStatus();
  }

  function renderBadgeAndStatus() {
    const info = core.deriveBadgeState(state.status, state.reachable);
    if (state.badgeHandle) {
      state.badgeHandle.setState(info.state);
    }
    const pill = document.getElementById('macros-status-pill');
    if (pill) {
      pill.className = `owo-pill ${info.pillClass}`;
      pill.textContent = info.label;
    }
    const subnavPill = document.getElementById('macros-subnav-status');
    if (subnavPill) {
      const embeddedInfo = core.deriveEmbeddedStatusPill(
        state.tab,
        state.status,
        state.reachable,
        state.permissions
      );
      subnavPill.className = `owo-pill ${embeddedInfo.pillClass} macros-subnav-status`;
      subnavPill.textContent = embeddedInfo.label;
    }
  }

  function renderProfileSwitcher() {
    const host = document.getElementById('profile-switcher');
    clearNode(host);
    for (const prof of core.PROFILES) {
      const btn = el('button', 'owo-segment', prof.shortLabel || prof.label);
      btn.type = 'button';
      const active = state.profile === prof.id;
      btn.classList.toggle('is-active', active);
      btn.setAttribute('aria-pressed', String(active));
      btn.dataset.profile = prof.id;
      btn.title = prof.deviceTitle || prof.label;
      btn.addEventListener('click', () => handleSwitchProfile(prof.id));
      host.appendChild(btn);
    }
  }

  function slotAccentForIndex(idx) {
    const mod = idx % 3;
    if (mod === 1) return 'info';
    if (mod === 2) return 'purple';
    return 'brass';
  }

  function renderKeypadGrid() {
    const grid = document.getElementById('keypad-grid');
    clearNode(grid);

    const profMeta = core.PROFILES.find((p) => p.id === state.profile) || core.PROFILES[0];
    grid.className = `owo-keypad-grid ${profMeta.gridClass}`;

    const slots = core.slotsForProfile(state.profile, state.actions);
    if (!slots.some((s) => s.slot === state.selectedSlot) && slots.length > 0) {
      state.selectedSlot = slots[0].slot;
    }

    slots.forEach((entry, idx) => {
      const tile = el('button', 'owo-keycap-tile');
      tile.type = 'button';
      tile.setAttribute('role', 'option');
      const selected = entry.slot === state.selectedSlot;
      tile.classList.toggle('is-selected', selected);
      tile.setAttribute('aria-selected', String(selected));
      tile.dataset.slot = entry.slot;
      tile.dataset.slotAccent = slotAccentForIndex(idx);

      const displayCode = (core.SLOT_DISPLAY_CODES && core.SLOT_DISPLAY_CODES[entry.slot]) || entry.keyName;
      tile.appendChild(el('span', 'owo-keycap-code', displayCode));

      const labelText = entry.action && entry.action.label ? entry.action.label : 'Unbound';
      tile.appendChild(el('span', 'owo-keycap-label', labelText));

      const metaText = entry.kind
        ? `${entry.keyName} · ${entry.kind.toUpperCase()}`
        : `${entry.keyName} · Empty`;
      tile.appendChild(el('span', 'owo-keycap-meta owo-mono', metaText));

      tile.addEventListener('click', () => {
        state.selectedSlot = entry.slot;
        state.lastCapturedChord = null;
        state.lastTestFeedback = null;
        renderKeypadGrid();
        populateEditorForSelectedSlot();
      });

      grid.appendChild(tile);
    });

    const inactive = core.inactiveBindingsForProfile(state.profile, state.actions);
    const wrap = document.getElementById('inactive-bindings-wrap');
    const summary = document.getElementById('inactive-bindings-summary');
    const list = document.getElementById('inactive-bindings-list');
    clearNode(list);

    if (inactive.length === 0) {
      wrap.classList.add('is-hidden');
    } else {
      wrap.classList.remove('is-hidden');
      summary.textContent = `Inactive bindings (other profile) — ${inactive.length} preserved`;
      for (const item of inactive) {
        const li = el('li', 'owo-inactive-item');
        const left = el('span', 'owo-mono', `${item.slot} (${item.keyName})`);
        const right = el('span', 'owo-muted', `${(item.kind || '').toUpperCase()}: ${core.describeActionSummary(item.action)}`);
        li.appendChild(left);
        li.appendChild(right);
        list.appendChild(li);
      }
    }
  }

  function renderCaptureFeedback() {
    const node = document.getElementById('editor-capture-feedback');
    const captureBtn = document.getElementById('btn-capture-trigger');
    if (state.capturingKey) {
      captureBtn.textContent = 'Listening… (Esc)';
      captureBtn.classList.add('owo-btn-primary');
      node.textContent = 'Press any key, hotkey chord, or keypad button to capture…';
      node.classList.remove('is-hidden');
      return;
    }
    captureBtn.textContent = 'Capture Key';
    captureBtn.classList.remove('owo-btn-primary');
    if (state.lastTestFeedback) {
      node.textContent = state.lastTestFeedback;
      node.classList.remove('is-hidden');
    } else if (state.lastCapturedChord) {
      node.textContent = `Captured trigger: ${state.lastCapturedChord}`;
      node.classList.remove('is-hidden');
    } else {
      node.textContent = '';
      node.classList.add('is-hidden');
    }
  }

  function onCaptureKeyDown(event) {
    if (!state.capturingKey) {
      return;
    }
    if (event.key === 'Escape') {
      event.preventDefault();
      stopKeyCapture();
      return;
    }
    const chord = core.formatCapturedKeyChord(event);
    if (!chord) {
      return;
    }
    event.preventDefault();
    event.stopPropagation();
    state.lastCapturedChord = chord;
    state.lastTestFeedback = null;
    stopKeyCapture();
    updateTriggerDisplay();
    renderCaptureFeedback();
  }

  function startKeyCapture() {
    state.capturingKey = true;
    state.lastTestFeedback = null;
    window.addEventListener('keydown', onCaptureKeyDown, true);
    renderCaptureFeedback();
  }

  function stopKeyCapture() {
    state.capturingKey = false;
    window.removeEventListener('keydown', onCaptureKeyDown, true);
    renderCaptureFeedback();
  }

  function updateTriggerDisplay() {
    const slot = state.selectedSlot;
    const keyName = core.SLOT_KEY_NAMES[slot] || slot.toUpperCase();
    const displayCode = (core.SLOT_DISPLAY_CODES && core.SLOT_DISPLAY_CODES[slot]) || keyName;
    const triggerNode = document.getElementById('editor-trigger-display');
    if (triggerNode) {
      triggerNode.textContent = state.lastCapturedChord
        ? `Pad ${displayCode} (${keyName}) · ${state.lastCapturedChord}`
        : `Pad ${displayCode} · ${keyName}`;
    }
  }

  function setEditorKind(kind) {
    state.editorKind = kind === 'run' || kind === 'script' ? kind : 'type';
    const buttons = document.querySelectorAll('#editor-kind-switcher .owo-segment');
    for (const btn of buttons) {
      const active = btn.dataset.kind === state.editorKind;
      btn.classList.toggle('is-active', active);
      btn.setAttribute('aria-pressed', String(active));
    }
    document.getElementById('editor-pane-type').classList.toggle('is-hidden', state.editorKind !== 'type');
    document.getElementById('editor-pane-run').classList.toggle('is-hidden', state.editorKind !== 'run');
    document.getElementById('editor-pane-script').classList.toggle('is-hidden', state.editorKind !== 'script');
    setBanner(document.getElementById('editor-inline-error'), '');
  }

  function updateTypeCounter() {
    const input = document.getElementById('editor-type-input');
    const counter = document.getElementById('editor-type-counter');
    counter.textContent = `${input.value.length} / 1024`;
  }

  function renderArgvList() {
    const host = document.getElementById('editor-argv-list');
    clearNode(host);
    if (!Array.isArray(state.editorArgv) || state.editorArgv.length === 0) {
      state.editorArgv = [''];
    }
    state.editorArgv.forEach((argVal, idx) => {
      const row = el('div', 'owo-argv-row');
      const input = el('input', 'owo-input owo-mono');
      input.type = 'text';
      input.maxLength = 512;
      input.value = argVal;
      input.placeholder = idx === 0 ? '/usr/bin/open' : `arg ${idx}`;
      input.setAttribute('aria-label', `Command argument ${idx + 1}`);
      input.addEventListener('input', () => {
        state.editorArgv[idx] = input.value;
      });

      const removeBtn = el('button', 'owo-btn owo-btn-sm', '×');
      removeBtn.type = 'button';
      removeBtn.setAttribute('aria-label', `Remove argument ${idx + 1}`);
      removeBtn.disabled = state.editorArgv.length <= 1;
      removeBtn.addEventListener('click', () => {
        if (state.editorArgv.length > 1) {
          state.editorArgv.splice(idx, 1);
          renderArgvList();
        }
      });

      row.appendChild(input);
      row.appendChild(removeBtn);
      host.appendChild(row);
    });
  }

  function populateEditorForSelectedSlot() {
    const slot = state.selectedSlot;
    const keyName = core.SLOT_KEY_NAMES[slot] || slot.toUpperCase();
    const displayCode = (core.SLOT_DISPLAY_CODES && core.SLOT_DISPLAY_CODES[slot]) || keyName;
    const existing = state.actions[slot] || null;

    document.getElementById('editor-slot-heading').textContent = `SLOT / INTERCEPT EDITOR · ${displayCode}`;
    document.getElementById('editor-slot-subtitle').textContent = `Editing slot ${slot} (${keyName})`;
    document.getElementById('editor-slot-kbd').textContent = keyName;
    document.getElementById('editor-label').value = existing && existing.label ? existing.label : '';
    updateTriggerDisplay();
    renderCaptureFeedback();

    const kind = core.actionKindOf(existing) || 'type';
    document.getElementById('editor-type-input').value = kind === 'type' && existing ? existing.type : '';
    updateTypeCounter();
    state.editorArgv = kind === 'run' && existing && existing.run.length > 0 ? existing.run.slice() : [''];
    renderArgvList();
    document.getElementById('editor-script-input').value = kind === 'script' && existing ? existing.script : '';

    setEditorKind(kind);

    const hasExisting = Boolean(existing);
    document.getElementById('btn-test-slot').disabled = !hasExisting;
    document.getElementById('btn-clear-slot').disabled = !hasExisting;
    setBanner(document.getElementById('editor-inline-error'), '');
  }

  function renderHopCollisionWarning() {
    const select = document.getElementById('hop-hotkey-select');
    const wrap = document.getElementById('hop-collision-wrap');
    const pill = document.getElementById('hop-collision-pill');
    const hit = core.detectHopCollision(select.value, state.profile, state.actions);
    if (hit) {
      pill.textContent = `Collides with active slot ${hit.slot} (${hit.keyName})`;
      wrap.classList.remove('is-hidden');
    } else {
      wrap.classList.add('is-hidden');
    }
  }

  function renderHopCard() {
    const enabledBox = document.getElementById('hop-enabled');
    enabledBox.checked = Boolean(state.enabled);

    const select = document.getElementById('hop-hotkey-select');
    if (select.options.length === 0) {
      for (const key of core.FUNCTION_KEYS) {
        const opt = el('option', '', key);
        opt.value = key;
        select.appendChild(opt);
      }
    }
    select.value = state.hopHotkey || 'F13';
    renderHopCollisionWarning();

    const timeoutInput = document.getElementById('hop-timeout-input');
    timeoutInput.value = String(state.muxProbeTimeoutMs || 500);

    const list = document.getElementById('fallback-terminals-list');
    clearNode(list);

    const ordered = state.fallbackTerminals.slice();
    const disabledTerms = core.FALLBACK_TERMINALS.filter((t) => !ordered.includes(t.id));

    ordered.forEach((termId, idx) => {
      const meta = core.FALLBACK_TERMINALS.find((t) => t.id === termId) || { id: termId, label: termId };
      const li = el('li', 'owo-terminal-row');
      const label = el('label', 'owo-terminal-label');
      const cb = document.createElement('input');
      cb.type = 'checkbox';
      cb.checked = true;
      cb.addEventListener('change', () => {
        state.fallbackTerminals = state.fallbackTerminals.filter((id) => id !== termId);
        renderHopCard();
      });
      label.appendChild(cb);
      label.appendChild(el('span', '', `${idx + 1}. ${meta.label}`));
      li.appendChild(label);

      const btns = el('div', 'owo-terminal-order-btns');
      const upBtn = el('button', 'owo-btn owo-btn-sm', '↑');
      upBtn.type = 'button';
      upBtn.setAttribute('aria-label', `Move ${meta.label} up`);
      upBtn.disabled = idx === 0;
      upBtn.addEventListener('click', () => {
        state.fallbackTerminals = core.moveFallbackTerminal(state.fallbackTerminals, idx, -1);
        renderHopCard();
      });

      const downBtn = el('button', 'owo-btn owo-btn-sm', '↓');
      downBtn.type = 'button';
      downBtn.setAttribute('aria-label', `Move ${meta.label} down`);
      downBtn.disabled = idx === ordered.length - 1;
      downBtn.addEventListener('click', () => {
        state.fallbackTerminals = core.moveFallbackTerminal(state.fallbackTerminals, idx, 1);
        renderHopCard();
      });

      btns.appendChild(upBtn);
      btns.appendChild(downBtn);
      li.appendChild(btns);
      list.appendChild(li);
    });

    for (const meta of disabledTerms) {
      const li = el('li', 'owo-terminal-row');
      const label = el('label', 'owo-terminal-label');
      const cb = document.createElement('input');
      cb.type = 'checkbox';
      cb.checked = false;
      cb.addEventListener('change', () => {
        if (!state.fallbackTerminals.includes(meta.id) && state.fallbackTerminals.length < 4) {
          state.fallbackTerminals = state.fallbackTerminals.concat([meta.id]);
          renderHopCard();
        }
      });
      label.appendChild(cb);
      label.appendChild(el('span', 'owo-muted', `${meta.label} (disabled)`));
      li.appendChild(label);
      list.appendChild(li);
    }
  }

  function pillClassForPermission(raw) {
    if (raw === 'granted') {
      return 'owo-pill--happy';
    }
    if (raw === 'denied' || raw === 'not_granted') {
      return 'owo-pill--alert';
    }
    if (raw === 'prompted' || raw === 'not_determined') {
      return 'owo-pill--thinking';
    }
    return 'owo-pill--idle';
  }

  function renderSetupRulesAndHardware() {
    const rules = core.buildInterceptRules({
      hopHotkey: state.hopHotkey,
      enabled: state.enabled,
      profile: state.profile,
      actions: state.actions,
    });
    const rulesCount = document.getElementById('intercept-rules-count');
    if (rulesCount) {
      rulesCount.textContent = `${rules.length} ${rules.length === 1 ? 'rule' : 'rules'}`;
    }
    const rulesList = document.getElementById('intercept-rules-list');
    if (rulesList) {
      clearNode(rulesList);
      for (const rule of rules) {
        const li = el('li', 'macros-rule-row');
        li.appendChild(el('span', 'macros-rule-trigger owo-mono', rule.trigger));
        li.appendChild(el('span', 'macros-rule-target owo-mono', `${rule.label} · ${rule.summary}`));
        rulesList.appendChild(li);
      }
    }

    const hwList = document.getElementById('hardware-profiles-list');
    const hwCount = document.getElementById('hardware-devices-count');
    if (hwCount) {
      hwCount.textContent = `${core.PROFILES.length} DEVICES`;
    }
    if (hwList) {
      clearNode(hwList);
      for (const prof of core.PROFILES) {
        const li = document.createElement('li');
        const active = state.profile === prof.id;
        const btn = el('button', active ? 'macros-device-row is-active' : 'macros-device-row');
        btn.type = 'button';
        btn.dataset.profile = prof.id;
        btn.setAttribute('aria-pressed', String(active));
        btn.appendChild(el('span', '', prof.deviceTitle || prof.label));
        const badge = el('span', active ? 'owo-pill owo-pill--happy' : 'owo-pill owo-pill--idle', active ? 'ACTIVE' : 'READY');
        btn.appendChild(badge);
        btn.addEventListener('click', () => handleSwitchProfile(prof.id));
        li.appendChild(btn);
        hwList.appendChild(li);
      }
    }
  }

  function renderPermissionsAndHealth() {
    const accState = state.permissions.accessibility || 'not_granted';
    const accPill = document.getElementById('perm-accessibility-pill');
    accPill.className = `owo-pill ${pillClassForPermission(accState)}`;
    accPill.textContent = accState;

    const autoMap = state.permissions.automation && typeof state.permissions.automation === 'object'
      ? state.permissions.automation
      : {};
    const autoValues = Object.values(autoMap);
    const autoOverall = autoValues.length === 0
      ? 'not_determined'
      : autoValues.some((v) => v === 'granted')
        ? 'granted'
        : autoValues.some((v) => v === 'denied')
          ? 'denied'
          : 'not_determined';
    const autoPill = document.getElementById('perm-automation-pill');
    autoPill.className = `owo-pill ${pillClassForPermission(autoOverall)}`;
    autoPill.textContent = autoOverall;

    const autoTargets = document.getElementById('perm-automation-targets');
    clearNode(autoTargets);
    for (const term of core.FALLBACK_TERMINALS) {
      const st = autoMap[term.bundleId] || 'not_determined';
      const chip = el('span', `owo-pill ${pillClassForPermission(st)}`, `${term.label}: ${st}`);
      autoTargets.appendChild(chip);
    }

    const sockPill = document.getElementById('perm-socket-pill');
    sockPill.className = state.reachable ? 'owo-pill owo-pill--happy' : 'owo-pill owo-pill--alert';
    sockPill.textContent = state.reachable ? '0600 AF_UNIX online' : '0600 AF_UNIX offline';

    renderSetupRulesAndHardware();

    const kv = document.getElementById('daemon-health-kv');
    clearNode(kv);
    const st = state.status || {};
    const rows = [
      ['Service', st.service || 'macros'],
      ['Version', st.version || '—'],
      ['PID / Uptime', st.pid ? `${st.pid} (${st.uptime_secs || 0}s)` : '—'],
      ['Policy Tier', st.policy_tier || 'allow'],
      ['Registered Hotkeys', st.registered_hotkey_count !== undefined ? String(st.registered_hotkey_count) : '—'],
      ['Configured Actions', st.action_count !== undefined ? String(st.action_count) : String(Object.keys(state.actions).length)],
      ['Socket Path', st.socket_path || '~/Library/Application Support/owo/macros/control.sock'],
      ['Config Path', st.config_path || '~/.config/owo/macros.toml'],
    ];
    for (const [k, v] of rows) {
      const row = el('div', 'owo-kv-row');
      row.appendChild(el('dt', 'owo-kv-key', k));
      row.appendChild(el('dd', 'owo-kv-val owo-mono', v));
      kv.appendChild(row);
    }
  }

  function renderAll() {
    renderBadgeAndStatus();
    renderProfileSwitcher();
    renderKeypadGrid();
    populateEditorForSelectedSlot();
    renderHopCard();
    renderPermissionsAndHealth();
  }

  async function refreshAll() {
    const errorBanner = document.getElementById('macros-error-banner');
    try {
      const [statusRes, profileRes, actionsRes, permRes] = await Promise.all([
        ui.call('/api/svc/macros/get_status', {}),
        ui.call('/api/svc/macros/get_profile', {}),
        ui.call('/api/svc/macros/list_actions', {}),
        ui.call('/api/svc/macros/permission_status', {}),
      ]);

      state.reachable = true;
      state.status = statusRes || {};
      state.profile = core.normalizeProfile((profileRes && profileRes.keypad_profile) || state.status.keypad_profile);
      state.hopHotkey = (profileRes && profileRes.hop_hotkey) || state.status.hop_hotkey || 'F13';
      state.enabled = profileRes && typeof profileRes.enabled === 'boolean'
        ? profileRes.enabled
        : state.status.enabled !== false;
      state.muxProbeTimeoutMs = (profileRes && profileRes.mux_probe_timeout_ms) || state.status.mux_probe_timeout_ms || 500;
      state.fallbackTerminals = Array.isArray(profileRes && profileRes.fallback_terminals)
        ? profileRes.fallback_terminals.slice()
        : Array.isArray(state.status.fallback_terminals)
          ? state.status.fallback_terminals.slice()
          : ['ghostty', 'iterm2'];
      state.actions = (actionsRes && actionsRes.actions && typeof actionsRes.actions === 'object')
        ? actionsRes.actions
        : {};
      state.permissions = {
        accessibility: (permRes && permRes.accessibility) || (state.status.accessibility_granted ? 'granted' : 'not_granted'),
        automation: (permRes && permRes.automation) || {},
      };

      setBanner(errorBanner, state.status.config_warning ? `Config warning: ${state.status.config_warning}` : '');

      if (!state.tabPinnedByUser) {
        const nextTab = core.resolveInitialTab(
          window.location.pathname,
          window.location.hash,
          state.permissions.accessibility === 'granted'
        );
        setActiveTab(nextTab, false);
      }

      renderAll();
    } catch (err) {
      state.reachable = false;
      setBanner(errorBanner, `OwO Macros daemon unavailable: ${err && err.message ? err.message : 'connection failed'}`);
      renderAll();
    }
  }

  async function handleSwitchProfile(profileId) {
    if (profileId === state.profile) {
      return;
    }
    try {
      const res = await callMacrosTool('set_profile', { keypad_profile: profileId });
      if (res && res.cancelled) {
        return;
      }
      ui.toast(`Switched profile to ${profileId}`, 'ok');
      await refreshAll();
    } catch (err) {
      ui.toast(err.message || 'Failed to switch profile', 'error');
    }
  }

  async function handleSaveSlot() {
    const errNode = document.getElementById('editor-inline-error');
    const input = {
      slot: state.selectedSlot,
      kind: state.editorKind,
      label: document.getElementById('editor-label').value,
      type: document.getElementById('editor-type-input').value,
      run: state.editorArgv.slice(),
      script: document.getElementById('editor-script-input').value,
    };

    const validated = core.validateAndBuildActionPayload(input);
    if (!validated.ok) {
      setBanner(errNode, validated.error);
      return;
    }
    setBanner(errNode, '');

    try {
      const res = await callMacrosTool('set_action', validated.payload);
      if (res && res.cancelled) {
        return;
      }
      state.lastTestFeedback = `Saved ${state.selectedSlot} (${state.editorKind})`;
      ui.toast(`Saved slot ${state.selectedSlot}`, 'ok');
      await refreshAll();
    } catch (err) {
      setBanner(errNode, err.message || 'Failed to save slot action');
    }
  }

  async function handleTestSlot() {
    const errNode = document.getElementById('editor-inline-error');
    setBanner(errNode, '');
    try {
      const res = await callMacrosTool('run_action', { slot: state.selectedSlot });
      if (res && res.cancelled) {
        return;
      }
      state.lastTestFeedback = `Test executed ${state.selectedSlot} successfully`;
      renderCaptureFeedback();
      ui.toast(`Executed ${state.selectedSlot}`, 'ok');
    } catch (err) {
      state.lastTestFeedback = `Test failed: ${err.message || 'execution error'}`;
      renderCaptureFeedback();
      setBanner(errNode, err.message || 'Failed to execute slot action');
    }
  }

  async function handleClearSlot() {
    const errNode = document.getElementById('editor-inline-error');
    setBanner(errNode, '');
    try {
      const res = await callMacrosTool('remove_action', { slot: state.selectedSlot });
      if (res && res.cancelled) {
        return;
      }
      state.lastCapturedChord = null;
      state.lastTestFeedback = `Cleared ${state.selectedSlot}`;
      ui.toast(`Cleared slot ${state.selectedSlot}`, 'ok');
      await refreshAll();
    } catch (err) {
      setBanner(errNode, err.message || 'Failed to clear slot action');
    }
  }

  async function handleToggleEnabled() {
    const enabled = document.getElementById('hop-enabled').checked;
    const errNode = document.getElementById('hop-inline-error');
    setBanner(errNode, '');
    try {
      const res = await callMacrosTool('set_enabled', { enabled });
      if (res && res.cancelled) {
        document.getElementById('hop-enabled').checked = state.enabled;
        return;
      }
      ui.toast(enabled ? 'Global hotkeys enabled' : 'Global hotkeys paused', 'ok');
      await refreshAll();
    } catch (err) {
      document.getElementById('hop-enabled').checked = state.enabled;
      setBanner(errNode, err.message || 'Failed to update enabled state');
    }
  }

  async function handleSaveHopKey() {
    const errNode = document.getElementById('hop-inline-error');
    const key = document.getElementById('hop-hotkey-select').value;
    setBanner(errNode, '');
    try {
      const res = await callMacrosTool('set_hop_hotkey', { hop_hotkey: key });
      if (res && res.cancelled) {
        return;
      }
      ui.toast(`Hop hotkey set to ${key}`, 'ok');
      await refreshAll();
    } catch (err) {
      setBanner(errNode, err.message || 'Failed to update hop hotkey');
    }
  }

  async function handleSaveHopSettings() {
    const errNode = document.getElementById('hop-inline-error');
    const timeoutVal = Number(document.getElementById('hop-timeout-input').value);
    const validated = core.validateHopSettings({
      mux_probe_timeout_ms: timeoutVal,
      fallback_terminals: state.fallbackTerminals,
    });
    if (!validated.ok) {
      setBanner(errNode, validated.error);
      return;
    }
    setBanner(errNode, '');
    try {
      const res = await callMacrosTool('set_hop_settings', validated.payload);
      if (res && res.cancelled) {
        return;
      }
      ui.toast('Saved F13 Hop settings', 'ok');
      await refreshAll();
    } catch (err) {
      setBanner(errNode, err.message || 'Failed to save hop settings');
    }
  }

  async function handleRequestPermission(permission) {
    try {
      await callMacrosTool('request_permission', { permission });
      ui.toast(`Requested ${permission} permission`, 'ok');
      await refreshAll();
    } catch (err) {
      ui.toast(err.message || `Failed to request ${permission} permission`, 'error');
    }
  }

  async function handleOpenPermissionSettings(permission) {
    try {
      await callMacrosTool('open_permission_settings', { permission });
      ui.toast(`Opened ${permission} System Settings`, 'ok');
    } catch (err) {
      ui.toast(err.message || `Failed to open ${permission} settings`, 'error');
    }
  }

  async function handleReloadConfig() {
    try {
      await callMacrosTool('reload_config', {});
      ui.toast('Reloaded macros.toml', 'ok');
      await refreshAll();
    } catch (err) {
      ui.toast(err.message || 'Failed to reload macros.toml', 'error');
    }
  }

  function wireEvents() {
    document.getElementById('tab-keymap').addEventListener('click', () => setActiveTab('keymap', true));
    document.getElementById('tab-setup').addEventListener('click', () => setActiveTab('setup', true));
    document.getElementById('btn-refresh').addEventListener('click', () => refreshAll());
    document.getElementById('btn-reload-config').addEventListener('click', handleReloadConfig);
    document.getElementById('btn-refresh-diagnostics').addEventListener('click', () => refreshAll());

    document.getElementById('btn-capture-trigger').addEventListener('click', () => {
      if (state.capturingKey) {
        stopKeyCapture();
      } else {
        startKeyCapture();
      }
    });

    const kindButtons = document.querySelectorAll('#editor-kind-switcher .owo-segment');
    for (const btn of kindButtons) {
      btn.addEventListener('click', () => setEditorKind(btn.dataset.kind));
    }

    document.getElementById('editor-type-input').addEventListener('input', updateTypeCounter);
    document.getElementById('btn-add-arg').addEventListener('click', () => {
      if (state.editorArgv.length < 32) {
        state.editorArgv.push('');
        renderArgvList();
      }
    });

    document.getElementById('btn-save-slot').addEventListener('click', handleSaveSlot);
    document.getElementById('btn-test-slot').addEventListener('click', handleTestSlot);
    document.getElementById('btn-clear-slot').addEventListener('click', handleClearSlot);

    document.getElementById('hop-enabled').addEventListener('change', handleToggleEnabled);
    document.getElementById('hop-hotkey-select').addEventListener('change', renderHopCollisionWarning);
    document.getElementById('btn-save-hop-key').addEventListener('click', handleSaveHopKey);
    document.getElementById('btn-save-hop-settings').addEventListener('click', handleSaveHopSettings);

    document.getElementById('btn-req-accessibility').addEventListener('click', () => handleRequestPermission('accessibility'));
    document.getElementById('btn-open-accessibility').addEventListener('click', () => handleOpenPermissionSettings('accessibility'));
    document.getElementById('btn-req-automation').addEventListener('click', () => handleRequestPermission('automation'));
    document.getElementById('btn-open-automation').addEventListener('click', () => handleOpenPermissionSettings('automation'));
  }

  function init() {
    if (typeof ui.syncEmbeddedMode === 'function') {
      ui.syncEmbeddedMode();
    }
    bootstrapToken();
    bootstrapTheme();

    const topbarActions = document.getElementById('macros-topbar-actions');
    state.badgeHandle = ui.mountProductBadge({
      slug: 'owo-macros',
      name: 'OwO Macros',
      iconBase: '/icons',
      state: 'idle',
      container: topbarActions,
    });

    const initialTab = core.resolveInitialTab(window.location.pathname, window.location.hash, true);
    setActiveTab(initialTab, false);

    wireEvents();
    renderAll();
    syncThemeFromServer();
    refreshAll();
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init);
  } else {
    init();
  }
})();
