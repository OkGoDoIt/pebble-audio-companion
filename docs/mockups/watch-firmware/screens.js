// Adding a watch that does not have the audio firmware yet: three ways through it. Classic script,
// loaded after ../two-watches/screens.js, whose pieces (window.KIT) it is built from. All data is
// invented. data-go names the next screen; `outside` is what happens away from this app.
(() => {
  const { T, glyph, tile, obj, dot, sys, list, sheet, chev, check, looking, stateCard, mockRound, quiet, NAME, ADD } = window.KIT;
  const R = NAME.round2, UNNAMED = 'Pebble\u00a04C1D', VERSION = 'v4.48.0-1640', NEEDS = 'Needs the audio firmware';
  const go = (html, to) => html.replace('<button', `<button data-go="${to}"`);
  const title = (s, cls = 'center') => T(`screenTitle ${cls}`, s, 'h1');
  const primary = (s, to) => `<button class="primary" data-go="${to}">${T('headline', s)}</button>`;
  const bordered = (s, to) => `<button class="bordered" data-go="${to}">${T('cardHead', s)}</button>`;
  const link = (s, to = '') => `<button class="link" ${to ? `data-go="${to}"` : ''}>${T('subBody', s)}</button>`;
  const other = quiet('time2', 'Recording', false);
  const end = (...x) => `<div class="end">${x.join('')}${other}</div>`;
  const listPage = (...rows) => sheet(`<div class="body" style="gap:12px">${title(ADD, '')}<div style="height:4px"></div>${rows.join('')}</div>`);
  const unknownTile = (side) => `<span class="tile s${side}">${T('headline', '?')}</span>`;
  const row = (asks, right, to) => `<button class="row" style="gap:12px" data-go="${to}">${asks ? unknownTile(36) : tile('round2', 36)}<span class="grow">${T('rowTitle', asks ? UNNAMED : R)}${T('footnote c-ter', NEEDS)}</span>${right}</button>`;
  const setUp = `<span class="setUp">${T('smallButton', 'Set Up')}</span>`;

  // The iOS menu. Only what is above it is this app's.
  const menu = (page, to) => ({ ...page, html: page.html + `<div class="dim"></div><div class="iosMenu"><div class="file"><span class="doc"></span><span class="grow">${T('cardHead', 'Pebble Round 2 firmware')}${T('footnote c-meta', '3.5 MB')}</span></div>
      <div class="apps"><button class="app pebble" data-go="${to}"><i>P</i>${T('caption', 'Pebble')}</button><span class="app"><i><svg width="30" height="26" viewBox="0 0 30 26" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linejoin="round" aria-hidden="true"><path d="M2 6a3 3 0 0 1 3-3h6l3 3.5h11a3 3 0 0 1 3 3V20a3 3 0 0 1-3 3H5a3 3 0 0 1-3-3zM2 11h26"/></svg></i>${T('caption', 'Save to Files')}</span><span class="app"><i>···</i>${T('caption', 'More')}</span></div></div>` });

  // One question, only when the watch has not said which one it is.
  const option = (w, shape, to) => `<button class="option" data-go="${to}">${obj(w, 'blank', 128)}<span style="height:6px"></span>${T('rowTitle', NAME[w])}${T('footnote c-meta', shape)}</button>`;
  const pair = (to) => `<div class="pair" style="gap:12px">${option('round2', 'Round screen', to)}${option('time2', 'Rectangular screen', to)}</div>`;
  const which = (to) => sheet(`<div class="body" style="gap:16px;padding-top:8px">${title(`Which watch is ${UNNAMED}?`, '')}${pair(to)}</div>${end()}`);

  // ══ Now ═══════════════════════════════════════════════════════════════════════════════════════
  const now = {
    list: () => sheet(`<div class="body" style="gap:12px">${title(ADD, '')}<div style="height:4px"></div>${list(looking)}
      ${go(stateCard('neutral', 'No watch ready to add', 'A new watch needs the audio firmware first.', 'Install Firmware'), 'which')}</div>`),
    which: () => sheet(`<div class="mid"><span class="heroBadge c-tint">${glyph('time2', 60)}<span class="badge" style="background:var(--tint)">↓</span></span>${title('Which watch do you have?')}
      ${T('bodyPlain c-ter center', 'Pebble Audio has firmware for these two.')}<div style="width:100%">${list(...[['time2', 'Rectangular screen'], ['round2', 'Round screen']].map(([w, s]) => `<button class="row" data-go="list"><span class="grow">${T('callout', NAME[w])}</span>${T('subBody c-meta', s)}${chev}</button>`))}</div></div>`),
  };

  // ══ A · In the list ═══════════════════════════════════════════════════════════════════════════
  const aCard = (sub, ...body) => `<div class="card"><div class="hstack" style="gap:12px">${tile('round2', 44)}<span class="grow">${T('headline', R)}${sub}</span></div>${body.join('')}</div>`;
  const aFound = (asked) => aCard(T('footnote c-meta', 'Connected to this iPhone'), T('subBody c-ter', 'It needs the audio firmware to record.'),
    primary(`Install for ${R}`, 'menu'), `<div class="links" style="margin:-6px 0 -8px">${link('About This Firmware')}${asked ? link('Change Watch', 'ask') : ''}</div>`);
  const A = {
    list: () => listPage(aFound(), list(looking)),
    ask: () => listPage(`<div class="card"><div class="hstack" style="gap:12px">${unknownTile(44)}<span class="grow">${T('headline', UNNAMED)}${T('footnote c-meta', 'Connected to this iPhone')}</span></div>${T('cardHead', 'Which watch is it?')}${pair('asked').replace(/class="option"/g, 'class="option" style="box-shadow:inset 0 0 0 1px var(--cardBorder)"').replace(/height="128" width="102.4"/g, 'height="96" width="76.8"')}</div>`, list(looking)),
    asked: () => listPage(aFound(true), list(looking)),
    menu: () => menu(sheet(`<div class="body" style="gap:12px">${title('Choose Pebble', '')}${T('bodyPlain c-ter', `It installs it on your ${R}.`)}<div style="height:4px"></div>${aFound()}</div>`), 'installing'),
    installing: () => listPage(aCard(`<span class="hstack" style="gap:6px">${dot('tint', 's')}${T('footnote c-ter', 'Installing in the Pebble app')}</span>`, T('subBody c-ter', 'It restarts by itself when it’s done.'), bordered('Send to Pebble Again', 'menu')), list(looking)),
    confirm: () => listPage(`<div class="card" style="align-items:center;gap:14px;padding:20px 16px">${mockRound(206)}${T('headline center', 'Confirm on your watch')}${T('subBody c-ter center', `${R} is asking to allow this phone to receive audio.`)}</div>`),
    done: () => sheet(`<div class="body" style="gap:12px;padding-top:44px">${title(ADD, '')}<div style="height:4px"></div>${aCard(`<span class="hstack" style="gap:6px"><span class="c-good">${check(13)}</span>${T('footnote c-ter', 'Ready')}</span>`)}</div>${end(primary('Done', 'list'))}`, false),
  };

  // ══ B · Three steps, one screen ═══════════════════════════════════════════════════════════════
  const step = (n, state, head, line, more = '') => `<div><span class="badge28 ${state}">${state === 'done' ? check(14) : n}</span><span class="grow">${T(state === 'later' ? 'callout c-ter' : 'headline', head)}${T('footnote c-ter', line)}${more}</span></div>`;
  const steps = (at, asked) => {
    const s = (n) => (n < at ? 'done' : n === at ? 'now' : 'later');
    return `<div style="width:100%"><div class="list steps">${[
      step(1, s(1), 'Send the audio firmware', at > 1 ? `${VERSION}, made for ${R}` : `Made for ${R}`),
      step(2, s(2), 'Let it install', at === 2 ? 'The Pebble app shows the progress. Your watch restarts by itself.' : at > 2 ? 'Installed.' : 'Your watch restarts by itself.',
        at === 2 ? `<span class="waitLine">${dot('tint', 's')}${T('footnote c-ter', `Waiting for ${R}`)}</span>` : ''),
      step(3, s(3), 'Allow this phone', at === 3 ? 'Choose Allow on your watch.' : at > 3 ? 'Allowed on your watch.' : 'Your watch asks once.'),
    ].join('')}</div></div>`;
  };
  const bPage = (pic, head, at, foot, cancel = true) => sheet(`<div class="mid" style="justify-content:flex-start;padding-top:${cancel ? 4 : 48}px"><div style="height:172px;display:grid;place-items:center">${pic}</div>${title(head)}${steps(at)}</div>${foot}`, cancel);
  const bGlyph = `<span class="heroBadge">${obj('round2', 'blank', 160)}</span>`;
  const B = {
    list: () => listPage(list(row(false, setUp, 'install'), looking)),
    ask: () => listPage(list(row(true, setUp, 'which'), looking)),
    which: () => which('asked'),
    install: () => bPage(bGlyph, `Set up ${R}`, 1, end(primary('Install Firmware', 'menu'), link('About This Firmware'))),
    asked: () => bPage(bGlyph, `Set up ${R}`, 1, end(primary('Install Firmware', 'menu'), `<div class="links">${link('About This Firmware')}${link('Change Watch', 'which')}</div>`)),
    menu: () => menu(sheet(`<div class="body" style="gap:8px">${title('Choose Pebble', '')}${T('bodyPlain c-ter', `It installs it on your ${R}.`)}<div style="height:10px"></div>${steps(1)}</div>`), 'installing'),
    installing: () => bPage(bGlyph, `Set up ${R}`, 2, end(T('footnote c-ter center', 'Nothing happening in the Pebble app?'), bordered('Send to Pebble Again', 'menu'))),
    confirm: () => bPage(mockRound(132), 'Confirm on your watch', 3, end()),
    done: () => bPage(`<span class="heroBadge">${obj('round2', 'ready', 160)}<span class="badge" style="right:12px;bottom:26px">${check(14)}</span></span>`, `${R} is ready`, 4, end(primary('Done', 'list')), false),
  };

  // ══ C · The watch itself ══════════════════════════════════════════════════════════════════════
  // One large watch that stays put while its screen and the words under it change.
  const big = (inner) => mockRound(244).replace(/aria-label="[^"]*"/, `aria-label="${R}"`).replace(/<div class="say"[\s\S]*$/, `<div class="face" style="left:7.1px;top:30.8px;width:244px;height:244px">${inner}</div></div>`);
  const arrow = '<svg width="86" height="86" viewBox="0 0 86 86" fill="none" stroke="currentColor" stroke-width="7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M43 10v44M24 37l19 19 19-19M16 75h54"/></svg>';
  const ring = '<svg class="ring" width="206" height="206" viewBox="0 0 206 206" fill="none" stroke="currentColor" stroke-width="9" stroke-linecap="round" aria-hidden="true"><circle cx="103" cy="103" r="96" opacity=".16"/><path d="M103 7a96 96 0 0 1 96 96"/></svg>';
  const cPage = (pic, head, line, foot, cancel = true) => sheet(`<div class="mid" style="justify-content:flex-start;padding-top:${cancel ? 24 : 68}px">${pic}<div style="height:4px"></div>${title(head)}${T('bodyPlain c-ter center" style="max-width:310px', line)}</div>${foot}`, cancel);
  const cInstall = (asked) => cPage(big(arrow), `${R} needs the audio firmware`, `Made for ${R}.`, end(primary('Install Firmware', 'menu'), `<div class="links">${link('About This Firmware')}${asked ? link('Change Watch', 'which') : ''}</div>`));
  const C = {
    list: () => listPage(list(row(false, chev, 'install'), looking)),
    ask: () => listPage(list(row(true, chev, 'which'), looking)),
    which: () => which('asked'),
    install: () => cInstall(false),
    asked: () => cInstall(true),
    menu: () => menu(sheet(`<div class="mid" style="justify-content:flex-start;padding-top:4px"><div>${obj('round2', 'blank', 160)}</div>${title('Choose Pebble')}${T('bodyPlain c-ter center" style="max-width:300px', `It installs it on your ${R}.`)}</div>`), 'installing'),
    installing: () => cPage(big(`${ring}`), 'Installing on your watch', `The Pebble app shows the progress. ${R} restarts by itself.`, end(link('Send to Pebble Again', 'menu'))),
    confirm: () => cPage(mockRound(244), 'Confirm on your watch', `${R} is asking to allow this phone to receive audio.`, end()),
    done: () => cPage(big(`<span style="color:var(--good)">${check(96)}</span>`), `${R} is ready`, 'You can record from it now.', end(primary('Done', 'list')), false),
  };

  // Where each flow goes, and what happens outside the app to move it on.
  const OUT = { installing: ['The watch restarts', 'confirm'], confirm: ['Allow on the watch', 'done'] };
  window.FLOWS = {
    A: { name: 'In the list', line: 'The watch’s card in the list does everything. You never leave this screen.', screens: A, order: ['list', 'menu', 'installing', 'confirm', 'done'], ask: ['ask', 'asked'] },
    B: { name: 'Three steps', line: 'Tapping the watch opens one screen with all three steps. They check off as you go.', screens: B, order: ['list', 'install', 'menu', 'installing', 'confirm', 'done'], ask: ['ask', 'which', 'asked'] },
    C: { name: 'The watch itself', line: 'One large watch and one thing at a time. The watch’s screen changes as you go.', screens: C, order: ['list', 'install', 'menu', 'installing', 'confirm', 'done'], ask: ['ask', 'which', 'asked'] },
    now: { name: 'Now', line: 'The app sees the watch, but only says that none is ready.', screens: now, order: ['list', 'which'], ask: [] },
  };
  window.OUTSIDE = OUT;
  window.LABEL = { list: 'Add a Watch', install: 'The watch', menu: 'The iOS menu', installing: 'Installing', confirm: 'On the watch', done: 'Done', ask: 'The watch hasn’t said its model', which: 'Which watch', asked: 'Answered' };
  const SIZES = { 375: [375, 812, 50], 430: [430, 932, 59] };
  window.flowPhone = (flow, screen, { w = 375, theme = 'light' } = {}) => {
    const s = window.FLOWS[flow].screens[screen](), [pw, ph, safe] = SIZES[w];
    return `<div class="phone fixed ${s.cls || ''}" data-theme="${theme}" data-flow="${flow}" data-screen="${screen}" style="--w:${pw};--h:${ph};--safe:${safe}">${sys(s.time)}${s.html}</div>`;
  };
})();
