// Every screen of the three directions, as functions that return HTML. Classic script so the page
// opens from disk. All data is invented. Words that already exist in the app are the app's
// (ios/App/DesignSystem/Copy*.swift); new words are marked NEW where they are first used.
(() => {
  const T = (cls, s, tag = 'span') => `<${tag} class="t ${cls}">${s}</${tag}>`;

  // ── System glyphs, drawn to match the SF Symbols the app uses ─────────────────────────────────
  const star = (x, y, r) => `<path d="M${x} ${y - r}Q${x + r * .14} ${y - r * .14} ${x + r} ${y}Q${x + r * .14} ${y + r * .14} ${x} ${y + r}Q${x - r * .14} ${y + r * .14} ${x - r} ${y}Q${x - r * .14} ${y - r * .14} ${x} ${y - r}z"/>`;
  const gear = (() => {
    let d = ''; const n = 8;
    for (let i = 0; i < n; i++) {
      const a = (i / n) * Math.PI * 2 - Math.PI / 2;
      const p = (r, o) => `${(12.5 + r * Math.cos(a + o)).toFixed(2)} ${(12.5 + r * Math.sin(a + o)).toFixed(2)}`;
      d += `${i ? 'L' : 'M'}${p(8.6, -.27)}L${p(11.2, -.17)}L${p(11.2, .17)}L${p(8.6, .27)}`;
    }
    return `<path fill="currentColor" stroke="currentColor" stroke-width="1" stroke-linejoin="round" fill-rule="evenodd" d="${d}z M12.5 8.7a3.8 3.8 0 1 0 0 7.6 3.8 3.8 0 0 0 0-7.6z"/>`;
  })();
  const I = {
    today: `<g stroke="currentColor" stroke-width="1.8" stroke-linecap="round"><path d="M3 10.6v3.8M6.8 6.4v12.2M10.6 2v21M14.4 7.6v9.8M18.2 4.4v16.2M22 9.6v5.8"/></g>`,
    history: `<g fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M3.8 12.5a9.6 9.6 0 1 1 2 5.9"/><path d="M13.4 7v5.9l2.8 3.6"/></g><path d="M1 11.2h5.8l-2.9 4.2z" fill="currentColor" stroke="currentColor" stroke-width=".8" stroke-linejoin="round"/>`,
    reminders: `<circle cx="5.6" cy="7" r="3.9" fill="currentColor"/><path d="M3.9 7.2l1.3 1.4 2.2-3" fill="none" stroke="var(--glass)" stroke-width="1.1" stroke-linecap="round" stroke-linejoin="round"/><g fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><circle cx="5.6" cy="17.8" r="3.2"/><path d="M12.6 7h10M12.6 17.8h10"/></g>`,
    ask: `<g fill="currentColor" stroke="currentColor" stroke-width=".8" stroke-linejoin="round">${star(14.6, 15.6, 7.6)}${star(6.4, 8.6, 3.8)}${star(12, 3.8, 2.4)}</g>`,
    settings: gear,
  };
  const ic = (d) => `<svg viewBox="0 0 25 25" aria-hidden="true">${d}</svg>`;
  const chev = '<svg class="chev" viewBox="0 0 8 14" fill="none" aria-hidden="true"><path d="M1.2 1.2L6.8 7l-5.6 5.8" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>';
  const spark = `<svg width="15" height="15" viewBox="0 0 25 25" class="c-tint" aria-hidden="true">${I.ask}</svg>`;
  const spinner = `<svg class="spin" viewBox="0 0 20 20" aria-hidden="true">${[...Array(8)].map((_, i) => `<path d="M10 2v4" stroke="currentColor" stroke-width="2" stroke-linecap="round" opacity="${(.2 + i * .1).toFixed(1)}" transform="rotate(${i * 45} 10 10)"/>`).join('')}</svg>`;
  const check = (s = 14) => `<svg width="${s}" height="${s}" viewBox="0 0 16 16" aria-hidden="true"><path d="M2.6 8.8l3.6 4 7-9.4" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/></svg>`;

  // ── The two watches as one-color glyphs ───────────────────────────────────────────────────────
  // time2 follows SF Symbols' `applewatch`, which the app shows today. round2 is its round sibling:
  // same strap, same line weight, same pale screen; one button on the left, three on the right.
  const GLYPH = {
    time2: { body: 'M77 17h46c6 0 10 3 12 9l6 19c1 4 4 7 8 9 10 6 17 17 17 30v76c0 13-7 24-17 30-4 2-7 5-8 9l-6 19c-2 6-6 9-12 9H77c-6 0-10-3-12-9l-6-19c-1-4-4-7-8-9-10-6-17-17-17-30V84c0-13 7-24 17-30 4-2 7-5 8-9l6-19c2-6 6-9 12-9z',
      hole: 'M72 61h56a24 24 0 0 1 24 24v74a24 24 0 0 1-24 24H72a24 24 0 0 1-24-24V85a24 24 0 0 1 24-24z', btn: '<rect x="160" y="83" width="16" height="32" rx="6"/>' },
    round2: { body: 'M100 47a75 75 0 1 1 0 150 75 75 0 0 1 0-150z', hole: 'M100 61a61 61 0 1 1 0 122 61 61 0 0 1 0-122z',
      strap: '<path d="M81 17h38c5.5 0 9 3 10 8l5 37a69 69 0 0 0-68 0l5-37c1-5 4.5-8 10-8zM81 227h38c5.5 0 9-3 10-8l5-37a69 69 0 0 1-68 0l5 37c1 5 4.5 8 10 8z"/>',
      btn: [-34, 0, 34, 180].map((a) => `<rect x="170" y="113" width="15" height="18" rx="4.5" transform="rotate(${a} 100 122)"/>`).join('') },
  };
  const glyph = (w, h, { sound = false, pale = true } = {}) => {
    const g = GLYPH[w]; const bars = [[70, 34], [85, 66], [100, 84], [115, 52], [130, 30]];
    return `<svg class="glyph" height="${h}" width="${(h * 186 / 212).toFixed(1)}" viewBox="7 16 186 212" fill="currentColor" aria-hidden="true">
      <path fill-rule="evenodd" d="${g.body} ${g.hole}"/>${g.strap || ''}${g.btn}${pale ? `<path d="${g.hole}" opacity=".3"/>` : ''}${sound ? bars.map(([x, b]) => `<rect x="${x - 4.5}" y="${122 - b / 2}" width="9" height="${b}" rx="4.5"/>`).join('') : ''}</svg>`;
  };
  const tile = (w, side, cls = '', o = {}) => `<span class="tile s${side} ${cls}">${glyph(w, side * .6, o)}</span>`;

  // ── The two watches as objects, in the tones of the onboarding drawing (WatchFaceMock) ────────
  // on: sound on the screen. ready: the time. charging: a bolt. away: faded, blank.
  const obj = (w, state, h, time = '9:41') => {
    const rect = w === 'time2';
    const face = {
      on: [14, 30, 20, 40, 26, 34, 16].map((b, i) => `<rect class="bars" x="${39.5 + i * 6.2}" y="${75 - b / 2}" width="3.6" height="${b}" rx="1.8"/>`).join(''),
      ready: `<text class="time" x="60" y="82">${time}</text>`,
      charging: '<path class="bolt" d="M63 58L49 78h9l-3 15 15-21h-9l3-14z" stroke="#34C759" stroke-width="1.6" stroke-linejoin="round"/>',
      away: '', blank: '',
    }[state];
    const body = rect
      ? `<path class="strap" d="M32 30V8a6 6 0 0 1 6-6h44a6 6 0 0 1 6 6v22zM32 120v22a6 6 0 0 0 6 6h44a6 6 0 0 0 6-6v-22z"/>
         <rect class="btn" x="13.5" y="67" width="6" height="16" rx="2"/>${[44, 67, 90].map((y) => `<rect class="btn" x="100.5" y="${y}" width="6" height="16" rx="2"/>`).join('')}
         <rect class="case" x="17" y="25" width="86" height="100" rx="19"/><rect class="glass" x="26" y="35" width="68" height="80" rx="9"/>`
      : `<path class="strap" d="M37 40V8a6 6 0 0 1 6-6h34a6 6 0 0 1 6 6v32zM37 110v32a6 6 0 0 0 6 6h34a6 6 0 0 0 6-6v-32z"/>
         ${[-33, 0, 33, 180].map((a) => `<rect class="btn" x="105" y="67" width="6" height="16" rx="2" transform="rotate(${a} 60 75)"/>`).join('')}
         <circle class="case" cx="60" cy="75" r="47.5"/><circle class="glass" cx="60" cy="75" r="41"/>`;
    return `<svg class="obj ${state === 'away' ? 'away' : ''}" height="${h}" width="${(h * .8).toFixed(1)}" viewBox="0 0 120 150" aria-hidden="true">${body}${face}</svg>`;
  };
  const slot = (h) => `<svg class="obj" height="${h}" width="${(h * .8).toFixed(1)}" viewBox="0 0 120 150" aria-hidden="true"><rect class="slot" x="17" y="25" width="86" height="100" rx="26"/><path class="plus" d="M60 62v26M47 75h26"/></svg>`;
  const batt = (p, bolt = false, cls = 'footnote') => {
    return `<span class="batt"><svg width="23" height="11" viewBox="0 0 23 11" aria-hidden="true"><rect x=".5" y=".5" width="19" height="10" rx="3" fill="none" stroke="currentColor" opacity=".55"/><rect x="2" y="2" width="${(16 * p / 100).toFixed(1)}" height="7" rx="1.6" fill="${bolt ? 'var(--good)' : 'currentColor'}"/><path d="M21 3.8v3.4c.9-.3 1.4-.9 1.4-1.7s-.5-1.4-1.4-1.7z" fill="currentColor" opacity=".55"/></svg>${T(cls + ' num', p + '%')}</span>`;
  };

  // ── Shared pieces ─────────────────────────────────────────────────────────────────────────────
  const NAME = { time2: 'Pebble Time\u00a02', round2: 'Pebble Round\u00a02' };  // the number stays with the word before it
  const dot = (k, s = '') => `<span class="dot ${k} ${s}"></span>`;
  const sys = (time) => `<div class="sys"><span class="clock">${time}</span><span class="icons">
    <svg width="18" height="12" viewBox="0 0 18 12" fill="currentColor"><rect y="8" width="3" height="4" rx="1"/><rect x="5" y="5.5" width="3" height="6.5" rx="1"/><rect x="10" y="3" width="3" height="9" rx="1"/><rect x="15" width="3" height="12" rx="1"/></svg>
    <svg width="17" height="12" viewBox="0 0 17 12" fill="currentColor"><path d="M8.5 2.2c2.5 0 4.8 1 6.5 2.6l1.2-1.3A11 11 0 0 0 8.5.4 11 11 0 0 0 .8 3.5L2 4.8a9.2 9.2 0 0 1 6.5-2.6zm0 3.6c1.5 0 2.9.6 3.9 1.6l1.3-1.3a7.3 7.3 0 0 0-10.4 0l1.3 1.3c1-1 2.4-1.6 3.9-1.6zm0 3.6c.6 0 1.1.2 1.5.6L8.5 11.6 7 10c.4-.4.9-.6 1.5-.6z"/></svg>
    <svg width="27" height="13" viewBox="0 0 27 13"><rect x=".5" y=".5" width="23" height="12" rx="3.8" fill="none" stroke="currentColor" opacity=".4"/><rect x="2" y="2" width="20" height="9" rx="2.5" fill="currentColor"/><path d="M25 4.5v4c.8-.3 1.4-1.1 1.4-2s-.6-1.7-1.4-2z" fill="currentColor" opacity=".45"/></svg></span></div>`;
  const TABS = [['today', 'Today'], ['history', 'History'], ['reminders', 'Reminders'], ['ask', 'Ask'], ['settings', 'Settings']];
  const tabbar = (on) => `<div class="tabbar">${TABS.map(([k, l]) => `<span class="tab ${k === on ? 'on' : ''}">${ic(I[k])}${l}</span>`).join('')}</div>`;
  const sw = (on, label) => `<span class="switch ${on ? 'on' : ''}" role="switch" aria-checked="${on}" aria-label="${label}"></span>`;
  const toggleRow = (title, sub, on) => `<div class="row" style="gap:12px"><span class="grow">${T('callout', title)}${sub ? T('footnote c-meta', sub) : ''}</span>${sw(on, title)}</div>`;
  const nav = (title, value = '') => `<button class="row stack"><span class="grow">${T('callout', title)}</span>${value ? T('subBody c-meta value num', value) : ''}${chev}</button>`;
  const tintRow = (title, sub = '') => `<button class="row"><span class="grow">${T('callout c-tint', title)}${sub ? T('footnote c-meta', sub) : ''}</span></button>`;
  const list = (...rows) => `<div class="list">${rows.join('')}</div>`;
  const footer = (s) => `<div class="footer">${T('footnote c-meta', s)}</div>`;

  const pauseRow = tintRow('Pause for a while…');
  const alertRows = toggleRow('Alert me about missed audio', 'Only long gaps, at most one an hour.', false)
    + toggleRow('Notify me when my recap is ready', 'Once a day, after the day ends.', true);
  const recordOne = toggleRow('Record from your Pebble', 'Capturing audio from your Pebble.', true);
  const recordTwo = toggleRow('Record from your watches', '', true);                                    // NEW
  // With two watches, what belongs to the phone or to both watches leaves the watch's own page.
  const group = (two) => list(
    nav('Transcription &amp; AI', 'Local only'), nav('People &amp; voices'), nav('Muse', 'Not set up'), nav('AI Assistants', 'Not set up'),
    nav('Reminders', 'Pebble Audio'), ...(two ? [nav('Quiet Time', 'Off'), nav('Pebble App Plugin', 'Connected')] : []),
    nav('Storage', '2.1 GB · 383 recordings'), nav('Privacy', 'Everything on this phone'), nav('About You'), nav('Diagnostics'));
  const rootFooter = footer('Recordings and transcripts stay on this phone.');
  const ADD = 'Add a Watch';                                                                            // NEW

  const settings = (two, ax, body) => ({ time: '9:41', html: `<div class="screen"><div class="titleRow">${T('tabTitle', 'Settings', 'h1')}</div>${body}${ax ? '' : group(two) + rootFooter}</div>${tabbar('settings')}` });
  const page = (title, body) => ({ time: '9:41', html: `<button class="back" aria-label="Back"><svg viewBox="0 0 11 20" fill="none"><path d="M9.6 1.4L1.6 10l8 8.6" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/></svg></button>
    <div class="screen pushed"><div class="navTitle">${T('tabTitle', title, 'h1')}</div>${body}</div>${tabbar('settings')}` });
  const sheet = (body, cancel = true) => ({ time: '9:41', cls: 'sheetHost', html: `<div class="sheet">${cancel ? `<button class="cancel">${T('bodyPlain', 'Cancel')}</button>` : ''}${body}</div>` });

  // The rest of a watch's own page: the same rows in every direction.
  const pageRows = (w) => list(nav('Name', NAME[w]), nav('Firmware', 'v4.48.0-1595'))
    + list(tintRow('Reconnect', 'Rebuilds the Bluetooth link when nothing is arriving. It does not ring the watch.'))
    + list(`<button class="row">${T('callout c-des', 'Remove This Watch…')}</button>`)                  // NEW (was Forget)
    + footer('Also revocable from the watch: Settings → Audio Companion.');
  const RECORD_THIS = 'Record from This Watch';                                                        // NEW

  // ── The prompt on the watch, round (the rectangular one is the onboarding drawing) ────────────
  const mockRound = (d = 206) => {
    const c = d / 2, k = d / 206;
    return `<div class="mock" style="width:${d + 12 * k}px;height:${d + 52 * k}px" role="img" aria-label="Audio Companion. Allow this phone to receive watch audio?">
      <svg width="${d + 12 * k}" height="${d + 52 * k}" viewBox="-6 -26 218 258"><g fill="var(--watchStrap)"><path d="M43 30V-18a8 8 0 0 1 8-8h104a8 8 0 0 1 8 8v48zM43 176v48a8 8 0 0 0 8 8h104a8 8 0 0 0 8-8v-48z"/></g>
        <g fill="var(--watchButton)">${[-31, 0, 31, 180].map((a) => `<rect x="203" y="88" width="9" height="30" rx="3" transform="rotate(${a} 103 103)"/>`).join('')}</g>
        <circle cx="103" cy="103" r="102.5" fill="var(--watchBezel)" stroke="var(--watchEdge)"/><circle cx="103" cy="103" r="94" fill="var(--watchScreen)"/></svg>
      <div class="say" style="left:${6 * k}px;top:${26 * k}px;width:206px;height:206px;transform:scale(${k});transform-origin:0 0;text-align:center;font-family:-apple-system,system-ui">
        <div style="font-size:12px;font-weight:700;line-height:15px;position:absolute;right:35px;top:42px">Allow ›</div>
        <div style="font-size:11px;font-weight:700;letter-spacing:.3px;line-height:13px;padding-top:72px">AUDIO COMPANION</div>
        <div style="font-size:13px;line-height:17.5px;padding:6px 30px 0">Allow this phone to receive watch audio?</div>
        <div style="font-size:12px;line-height:15px;color:#8A8A8E;position:absolute;right:35px;top:149px">Decline ›</div></div></div>`;
  };

  // ── Today ─────────────────────────────────────────────────────────────────────────────────────
  const wave = () => {
    const amp = (i) => 8 + (.22 + .74 * Math.abs(Math.sin(i * 1.7 + .6)) * (.72 + .28 * Math.sin(i * .37))) * 24;
    let s = '';
    for (let i = 0; i < 80; i++) {
      const q = (i > 30 && i < 36) || (i > 52 && i < 56);
      s += `<i style="--b:${q ? 4 : Math.min(32, amp(i)).toFixed(1)}px;--k:var(--${q ? 'quiet' : i < 48 ? 'tint' : 'captured'})"></i>`;
    }
    const leg = [['tint', 'Transcribed'], ['captured', 'Captured'], ['quiet', 'Quiet'], ['missing', 'Missing']]
      .map(([k, l]) => `<span><span class="dot l" style="color:var(--${k})"></span>${T('legend c-meta', l)}</span>`).join('');
    return `<div class="wave" role="img" aria-label="The last minute">${s}</div><div class="legendRow">${leg}</div>`;
  };
  const recHead = `<div class="hstack">${dot('good')}<span class="grow">${T('headline', 'Recording')}</span>${sw(true, 'Record')}</div>`;
  const restOfToday = `<div class="card"><div class="hstack"><span class="grow">${T('cardHead', '4 hr 12 min recorded')}</span></div>
      <div class="strip">${[[15, 8, 'tint'], [23, 6, 'quiet'], [29, 9.5, 'tint']].map(([l, w, k]) => `<i style="left:${l}%;width:${w}%;background:var(--${k})"></i>`).join('')}</div>
      <div class="axis">${[['6 AM', 1 / 24], ['noon', 7 / 24], ['6 PM', 13 / 24]].map(([l, f]) => `<span style="left:${(f * 100).toFixed(1)}%">${T('legend c-faint', l)}</span>`).join('')}</div></div>
    <div class="card" style="gap:8px"><div class="hstack" style="gap:6px">${spark}<span class="grow">${T('cardHead', 'Today so far')}</span>${T('caption c-faint', 'updated 1:40 PM')}${chev}</div>
      <span class="t subBody c-body" style="--l:23">Quiet morning. Coffee with Dana at 9:12, then an hour on the kitchen plans with Sam. You settled on the oak shelves.</span></div>
    <div class="hstack" style="padding-top:4px"><span class="grow">${T('sectionTitle', 'Reminders', 'h2')}</span>${T('chip c-tint', 'See all 4')}</div>
    ${list(...[['Send Dana the shelf measurements', 'Due today', 'c-att'], ['Ask Oliver about Saturday', '', '']].map(([a, b, c]) => `<div class="row" style="gap:12px"><span style="width:20px;height:20px;border-radius:50%;box-shadow:inset 0 0 0 1.6px var(--chevron);flex:none"></span><span class="grow">${T('callout', a)}${b ? T('footnote ' + c, b) : ''}</span>${chev}</div>`))}`;
  const today = (card, time, extra = '') => ({ time, fixed: true, html: `<div class="screen pushed"><div class="navTitle">${T('tabTitle', 'Today', 'h1')}</div>${card}${restOfToday}</div>${extra}${tabbar('today')}` });

  // ── Adding: the list, and what stops it ───────────────────────────────────────────────────────
  // Rows are watches that can be added: never one that already is, in any state.
  const looking = `<div class="row" style="gap:12px"><span style="width:36px;display:grid;place-items:center">${spinner}</span>${T('subBody c-meta', 'Looking for watches…')}</div>`;
  const chooseList = (...found) => sheet(`<div class="body" style="gap:12px">${T('screenTitle', ADD, 'h1')}<div style="height:4px"></div>
      ${list(...found.map(([w, n, s]) => `<button class="row" style="gap:12px">${tile(w, 36)}<span class="grow">${T('rowTitle', n)}${T('footnote c-meta', s)}</span>${chev}</button>`), looking)}</div>`);
  const stateCard = (color, head, line, action) => `<div class="card"><div class="hstack">${dot(color)}<span class="grow">${T('headline', head)}</span></div>${T('subBody c-ter', line)}
      <button class="bordered" style="margin-top:2px">${T('cardHead', action)}</button></div>`;

  const NOW = '2:06', THEN = '2:14';
  const WEARS = 'The one you wear does the recording.';                                          // NEW

  // ══ A · Side by side ══════════════════════════════════════════════════════════════════════════
  const aStatus = (state) => ({
    on: `<span class="hstack" style="gap:6px">${dot('good', 's')}${T('footnote', 'Recording')}</span>`,
    ready: `<span class="hstack" style="gap:6px">${T('footnote c-meta', 'Ready')}</span>`,
    away: `<span class="hstack" style="gap:6px">${T('footnote c-meta', 'Not connected')}</span>`,
  }[state]);
  const aCell = (w, state, p) => `<button>${obj(w, state, 104)}<span class="name">${T('rowTitle', NAME[w])}${chev}</span>${aStatus(state)}${p ? batt(p) : ''}</button>`;
  const aShelf = (...cells) => `<div class="shelf">${cells.join('')}</div>`;
  const aMini = (w, state, line, time) => `<div data-vt="${w}">${obj(w, state, 44, time)}<span class="grow">${T(`footnote ${state === 'on' ? '' : 'c-ter'}" style="font-weight:600`, NAME[w])}${line}</span></div>`;
  const aToday = (l, r) => `<div class="card">${recHead}<div class="pair">${l}${r}</div>${wave()}</div>`;
  const A = {
    'settings-one': (ax) => settings(false, ax, list(aShelf(
      `<button>${obj('time2', 'on', 104)}<span class="name">${T('rowTitle', NAME.time2)}${chev}</span>${aStatus('on')}${batt(78)}</button>`,
      `<button>${slot(104)}<span class="name">${T('rowTitle c-tint', ADD)}</span></button>`), recordOne, pauseRow, alertRows)),
    'settings-two': (ax) => settings(true, ax, list(aShelf(aCell('time2', 'on', 78), aCell('round2', 'ready', 64)), tintRow(ADD), recordTwo, pauseRow, alertRows)),
    'settings-away': (ax) => settings(true, ax, list(aShelf(aCell('time2', 'on', 78), aCell('round2', 'away', 0)), tintRow(ADD), recordTwo, pauseRow, alertRows)),
    'page-ready': () => page(NAME.round2, `<div class="card" style="align-items:center;gap:6px;padding:20px 16px 18px">${obj('round2', 'ready', 156)}<span style="height:6px"></span>${T('headline', 'Ready')}${batt(64, false, 'subBody')}
      <button class="smallBordered" style="margin-top:12px">${T('smallButton', RECORD_THIS)}</button></div>${pageRows('round2')}`),
    'page-recording': () => page(NAME.time2, `<div class="card" style="align-items:center;gap:6px;padding:20px 16px 18px">${obj('time2', 'on', 156)}<span style="height:6px"></span><span class="hstack">${dot('good')}${T('headline', 'Recording')}</span>${batt(78, false, 'subBody')}</div>${pageRows('time2')}`),
    'add-choose': () => sheet(`<div class="body" style="gap:12px">${T('screenTitle', 'Which watch?', 'h1')}<div style="height:4px"></div>
      <div class="pair" style="gap:12px;align-items:stretch">${[['round2', NAME.round2, 'Connected to this iPhone']].map(([w, n, s]) => `<button class="option">${obj(w, 'blank', 104)}<span style="height:6px"></span>${T('rowTitle', n)}${T('footnote c-meta', s)}</button>`).join('')}</div>
      <div class="hstack" style="padding:6px 4px">${spinner}${T('footnote c-meta', 'Looking for watches…')}</div></div>`),
    'add-allow': () => sheet(`<div class="mid"><div class="hstack" style="gap:14px;align-items:center;margin:0 -16px">
        <span class="vstack" style="align-items:center;gap:8px">${obj('time2', 'on', 112)}<span class="hstack" style="gap:6px">${dot('good', 's')}${T('footnote', 'Recording')}</span></span>${mockRound(200)}</div>
      ${T('screenTitle center', 'Confirm on your watch', 'h1')}<div class="wait">${dot('tint', 's')}${T('subBody c-ter', 'Pebble Round 2 is asking to allow this phone to receive audio.')}</div></div>`),
    'add-done': () => sheet(`<div class="mid"><div class="hstack" style="gap:36px;align-items:flex-start">${[['time2', 'on'], ['round2', 'ready']].map(([w, s]) => `<span class="vstack" style="align-items:center;gap:4px">${obj(w, s, 140)}<span style="height:6px"></span>${T('rowTitle', NAME[w])}${aStatus(s)}</span>`).join('')}</div><span></span>
      ${T('screenTitle center', 'Pebble Round 2 is added', 'h1')}${T('bodyPlain c-ter center" style="max-width:300px', WEARS)}</div>
      <div class="end"><button class="primary">${T('headline', 'Done')}</button></div>`, false),
    today: () => today(aToday(aMini('time2', 'on', batt(78)), aMini('round2', 'ready', `<span class="hstack" style="gap:6px">${T('footnote c-meta', 'Ready')}${batt(64)}</span>`, NOW)), NOW),
    'today-swap': () => today(aToday(aMini('time2', 'charging', `<span class="hstack" style="gap:6px">${T('footnote c-meta', 'Charging')}${T('footnote c-meta num', '41%')}</span>`), aMini('round2', 'on', `<span class="hstack" style="gap:6px">${T('footnote c-meta num', 'Since 2:14 PM')}</span>`)), THEN),
    glyphs: () => ({ panel: true, html: `<div class="card" style="gap:18px;padding:20px 12px"><div class="glyphRow">${[['time2', 'on', 'Recording'], ['round2', 'on', 'Recording']].map(([w, s, l]) => `<div>${obj(w, s, 156)}${T('footnote c-meta center', NAME[w])}</div>`).join('')}</div>
        <div class="glyphRow">${[['on', 'Recording'], ['ready', 'Ready'], ['charging', 'Charging'], ['away', 'Not connected']].map(([s, l]) => `<div>${obj('round2', s, 72)}${T('legend c-meta', l)}</div>`).join('')}</div>
        <div class="glyphRow">${[['on', 'Recording'], ['ready', 'Ready'], ['charging', 'Charging'], ['away', 'Not connected']].map(([s, l]) => `<div>${obj('time2', s, 72)}${T('legend c-meta', l)}</div>`).join('')}</div></div>
      <div class="card" style="align-items:center">${mockRound(206)}${T('footnote c-meta', 'The prompt on the watch')}</div>` }),
  };

  // ══ B · One more row ══════════════════════════════════════════════════════════════════════════
  const bRow = (w, word, cls, p) => `<button class="row top stack">${tile(w, 36)}<span class="grow">${T('rowTitle', NAME[w])}${T('footnote ' + cls, word)}</span>${p ? T('subBody c-meta num value" style="align-self:center', p + '%') : ''}<span style="align-self:center">${chev}</span></button>`;
  const bRowAx = (w, word, cls, p) => `<button class="row top">${tile(w, 36)}<span class="grow">${T('rowTitle', NAME[w])}${T('footnote ' + cls, word)}${p ? T('subBody c-meta num', p + '%') : ''}</span><span style="padding-top:22px">${chev}</span></button>`;
  const bOne = `<button class="row top">${tile('time2', 36)}<span class="grow">${T('rowTitle', NAME.time2)}${T('footnote c-good', 'Recording · connected')}</span>${chev}</button>`;
  const bDevice = (w, word, cls, p) => `<div class="card"><div class="row" style="gap:14px">${tile(w, 44)}<span class="grow">${T('headline', NAME[w])}${T('footnote ' + cls, word)}</span>${T('subBody c-meta num', p + '%')}</div></div>`;
  const bToday = (w) => `<div class="card">${recHead}<span data-vt="line">${T('footnote c-meta', NAME[w] + ' · connected')}</span>${wave()}</div>`;
  const bState = (w, d, word) => `<div class="row" style="gap:12px">${tile(w, 36)}<span class="grow">${T('rowTitle', NAME[w])}<span class="hstack" style="gap:6px">${d}${T('footnote c-ter', word)}</span></span></div>`;
  const B = {
    'settings-one': (ax) => settings(false, ax, list(bOne, tintRow(ADD), recordOne, pauseRow, alertRows)),
    'settings-two': (ax) => { const r = ax ? bRowAx : bRow; return settings(true, ax, list(r('time2', 'Recording', 'c-good', 78), r('round2', 'Ready', 'c-meta', 64), tintRow(ADD), recordTwo, pauseRow, alertRows)); },
    'settings-away': (ax) => settings(true, ax, list(bRow('time2', 'Recording', 'c-good', 78), bRow('round2', 'Not connected', 'c-meta', 0), tintRow(ADD), recordTwo, pauseRow, alertRows)),
    'page-ready': () => page('Watch', `${bDevice('round2', 'Ready', 'c-meta', 64)}${list(tintRow(RECORD_THIS))}${pageRows('round2')}`),
    'page-recording': () => page('Watch', `${bDevice('time2', 'Recording', 'c-good', 78)}${pageRows('time2')}`),
    'add-choose': () => chooseList(['round2', NAME.round2, 'Connected to this iPhone']),
    'add-allow': () => sheet(`<div class="mid">${mockRound(206)}${T('screenTitle center', 'Confirm on your watch', 'h1')}<div class="wait">${dot('tint', 's')}${T('subBody c-ter', 'Pebble Round 2 is asking to allow this phone to receive audio.')}</div></div>
      <div class="end">${`<div class="hstack">${dot('good', 's')}${T('footnote c-meta', 'Recording from Pebble Time 2')}</div>`}</div>`),
    'add-done': () => sheet(`<div class="body" style="gap:12px;padding-top:44px">${T('screenTitle', 'Pebble Round 2 is added', 'h1')}<div style="height:4px"></div>
      ${list(bState('time2', dot('good', 's'), 'Recording'), bState('round2', '', 'Ready'))}${footer(WEARS)}</div>
      <div class="end"><button class="primary">${T('headline', 'Done')}</button></div>`, false),
    today: () => today(bToday('time2'), NOW),
    'today-swap': () => today(bToday('round2'), THEN, `<div class="snack">${T('subBody', 'Now recording from Pebble Round 2')}</div>`),
    glyphs: () => ({ panel: true, html: `<div class="card" style="gap:22px;padding:22px 12px"><div class="glyphRow">${['time2', 'round2'].map((w) => `<div class="c-tint">${glyph(w, 104)}${T('footnote c-meta', NAME[w])}</div>`).join('')}</div>
        <div class="glyphRow" style="align-items:center">${['time2', 'round2'].map((w) => `<div style="flex-direction:row;gap:14px" class="c-tint">${tile(w, 44)}${tile(w, 36)}${glyph(w, 20)}</div>`).join('')}</div></div>
      <div class="card" style="align-items:center">${mockRound(206)}${T('footnote c-meta', 'The prompt on the watch')}</div>` }),
  };

  // ══ C · The watch in use ══════════════════════════════════════════════════════════════════════
  const cQuiet = (w, words, btn = true) => `<${btn ? 'button' : 'div'} class="quietLine ${btn ? 'btn' : ''}" data-vt="${w}">${`<span class="c-meta" style="width:${btn ? 52 : 18}px;display:grid;place-items:center;flex:none">${glyph(w, btn ? 22 : 18)}</span>`}<span class="grow">${T(btn ? 'subBody c-ter' : 'footnote c-ter', `${NAME[w]} · ${words}`)}</span>${btn ? chev : ''}</${btn ? 'button' : 'div'}>`;
  const cSubject = (w, p) => `<button class="row" style="gap:12px">${tile(w, 52, 'solid', { sound: true, pale: false })}<span class="grow">${T('sectionTitle', NAME[w])}<span class="hstack" style="gap:6px">${dot('good', 's')}${T('subBody c-ter num', `Recording · ${p}%`)}</span></span>${chev}</button>`;
  // Largest text: the name, the state, and the battery each take a line of their own.
  const cAx = (pic, name, lines) => `<button class="vstack" style="gap:8px;width:100%"><span class="hstack" style="justify-content:space-between">${pic}${chev}</span><span class="grow" style="width:100%">${name}${lines}</span></button>`;
  const cSubjectAx = (w, p) => cAx(tile(w, 52, 'solid', { sound: true, pale: false }), T('sectionTitle', NAME[w]), `<span class="hstack" style="gap:10px">${dot('good')}${T('subBody c-ter', 'Recording')}</span>${T('subBody c-ter num', p + '%')}`);
  const cQuietAx = (w, word, p) => cAx(`<span class="c-meta">${glyph(w, 34)}</span>`, T('subBody c-ter', NAME[w]), T('subBody c-ter', word) + T('subBody c-ter num', p + '%'));
  const cAdd = `<button class="linkButton" style="margin:-10px 0 -6px;padding:0 4px">${T('chip', ADD)}</button>`;
  const cToday = (w, line, q, words) => `<div class="card">${recHead}<div class="hstack" style="gap:12px" data-vt="${w}">${tile(w, 44, 'solid', { sound: true, pale: false })}<span class="grow">${T('headline', NAME[w])}${T('footnote c-meta num', line)}</span></div>${wave()}
      <div style="height:.5px;background:var(--hairline);margin-top:2px"></div>${cQuiet(q, words, false)}</div>`;
  const C = {
    'settings-one': (ax) => settings(false, ax, list(bOne, recordOne, pauseRow, alertRows) + cAdd),
    'settings-two': (ax) => settings(true, ax, list(...(ax ? [cSubjectAx('time2', 78), cQuietAx('round2', 'Ready', 64)] : [cSubject('time2', 78), cQuiet('round2', 'Ready · 64%')]), recordTwo, pauseRow, alertRows) + cAdd),
    'settings-away': (ax) => settings(true, ax, list(cSubject('time2', 78), cQuiet('round2', 'Not connected'), recordTwo, pauseRow, alertRows) + cAdd),
    'page-ready': () => page(NAME.round2, `<div class="card"><div class="hstack">${dot('neutral')}<span class="grow">${T('headline', 'Ready')}</span>${T('subBody c-meta num', '64%')}</div>${T('subBody c-ter', 'Records when you put it on.')}
      <button class="bordered" style="margin-top:2px">${T('cardHead', RECORD_THIS)}</button></div>${pageRows('round2')}`),
    'page-recording': () => page(NAME.time2, `<div class="card"><div class="hstack">${dot('good')}<span class="grow">${T('headline', 'Recording')}</span>${T('subBody c-meta num', '78%')}</div></div>${pageRows('time2')}`),
    'add-choose': B['add-choose'],                                                                      // chosen from B
    'add-two': () => chooseList(['round2', NAME.round2 + ' 4C1D', 'Connected to this iPhone'], ['round2', NAME.round2 + ' 9A07', 'Nearby']),
    'add-none': () => sheet(`<div class="body" style="gap:12px">${T('screenTitle', ADD, 'h1')}<div style="height:4px"></div>
      ${list(looking)}${stateCard('neutral', 'No watch ready to add', 'A new watch needs the audio firmware first.', 'Firmware Guide')}</div>`),              // NEW, NEW
    'add-declined': () => sheet(`<div class="body" style="justify-content:center">${stateCard('neutral', 'Declined on your watch', 'Pebble Round\u00a02 was not added.', 'Try Again')}</div>
      <div class="end">${cQuiet('time2', 'Recording', false)}</div>`),                                  // NEW line
    'add-lost': () => sheet(`<div class="body" style="justify-content:center">${stateCard('neutral', 'Lost the connection', 'Keep Pebble Round\u00a02 close to your phone.', 'Try Again')}</div>
      <div class="end">${cQuiet('time2', 'Recording', false)}</div>`),                                  // NEW, NEW
    'add-allow': () => sheet(`<div class="mid">${mockRound(244)}${T('screenTitle center', 'Confirm on your watch', 'h1')}<div class="wait">${dot('tint', 's')}${T('subBody c-ter', 'Pebble Round 2 is asking to allow this phone to receive audio.')}</div></div>
      <div class="end">${cQuiet('time2', 'Recording', false)}</div>`),
    'add-done': () => sheet(`<div class="mid"><span class="heroBadge c-tint">${glyph('round2', 96)}<span class="badge">${check(14)}</span></span>
      ${T('screenTitle center', 'Pebble Round 2 is ready', 'h1')}${T('bodyPlain c-ter center" style="max-width:300px', WEARS)}</div>
      <div class="end"><button class="primary">${T('headline', 'Done')}</button>${cQuiet('time2', 'Recording', false)}</div>`, false),
    today: () => today(cToday('time2', '78%', 'round2', 'Ready · 64%'), NOW),
    'today-swap': () => today(cToday('round2', 'Since 2:14 PM · 64%', 'time2', 'Charging · 41%'), THEN),
    glyphs: () => ({ panel: true, html: `<div class="card" style="gap:22px;padding:22px 12px"><div class="glyphRow">${['time2', 'round2'].map((w) => `<div>${tile(w, 52, 'solid" style="width:96px;height:96px;border-radius:24px', { sound: true, pale: false }).replace(/height="31.2" width="[\d.]+"/, 'height="60" width="52.6"')}${T('footnote c-meta', NAME[w])}</div>`).join('')}</div>
        <div class="glyphRow" style="align-items:center">${['time2', 'round2'].map((w) => `<div style="flex-direction:row;gap:14px">${tile(w, 52, 'solid', { sound: true, pale: false })}${tile(w, 44, 'solid', { sound: true, pale: false })}<span class="c-meta">${glyph(w, 20)}</span></div>`).join('')}</div></div>
      <div class="card" style="align-items:center">${mockRound(206)}${T('footnote c-meta', 'The prompt on the watch')}</div>` }),
  };

  // The pieces, for mockups that build on these (../watch-firmware/).
  window.KIT = { T, glyph, tile, obj, dot, sys, list, sheet, chev, check, spinner, looking, stateCard, mockRound, quiet: cQuiet, NAME, ADD };

  // ── Catalog ───────────────────────────────────────────────────────────────────────────────────
  window.DIRECTIONS = {
    A: { chosen: false, name: 'Side by side', line: 'Both watches are drawn as objects, always in the same place. The one recording has sound on its screen.', screens: A },
    B: { chosen: false, name: 'One more row', line: 'Today’s Settings list with a second watch row. The home screen only changes the watch’s name.', screens: B },
    C: { chosen: true, name: 'The watch in use', line: 'The watch you are wearing is the subject. The other is one quiet line under it. The list of watches to add is B’s.', screens: C },
  };
  window.SCREENS = [
    ['settings-one', '1', 'Settings, one watch'], ['settings-two', '2', 'Settings, two watches'], ['settings-away', '2', 'Settings, the other not connected'],
    ['page-ready', '3', 'A watch’s page, ready'], ['page-recording', '3', 'A watch’s page, recording'],
    ['add-choose', '4', 'Adding: choose'], ['add-allow', '4', 'Adding: allow on the watch'], ['add-done', '4', 'Adding: done'],
    ['today', '5', 'Today'], ['today-swap', '5', 'Today, just after a swap'], ['glyphs', '6', 'The two watches, drawn'],
  ];
  // Drawn for the chosen direction only.
  window.STATES = [
    ['add-none', 'Adding: nothing to add'], ['add-declined', 'Adding: declined on the watch'], ['add-lost', 'Adding: lost while asking'], ['add-two', 'Adding: two to choose from'],
  ];
  window.SIZES = { 375: [375, 812, 50], 430: [430, 932, 59] };
  window.phoneHTML = (dir, screen, { w = 375, theme = 'light', ax = false } = {}) => {
    const s = window.DIRECTIONS[dir].screens[screen](ax);
    const [pw, ph, safe] = window.SIZES[w];
    return `<div class="phone ${s.cls || ''} ${s.panel ? 'panel' : ''} ${s.fixed ? 'fixed' : ''} ${ax ? 'ax5' : ''}" data-theme="${theme}" data-dir="${dir}" data-screen="${screen}" style="--w:${pw};--h:${ph};--safe:${safe}">${s.panel ? '' : sys(s.time)}${s.html}</div>`;
  };
})();
