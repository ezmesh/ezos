/* No analytics, external requests, or fragment transmission. */
'use strict';
(() => {
  const toggle = document.querySelector('.menu-toggle');
  const sidebar = document.querySelector('#side-body');
  const mobile = matchMedia('(max-width: 800px)');
  function setMenu(open) {
    sidebar.hidden = !open;
    toggle.setAttribute('aria-expanded', String(open));
  }
  function resize() {
    toggle.hidden = !mobile.matches;
    setMenu(!mobile.matches);
  }
  toggle.addEventListener('click', () => setMenu(sidebar.hidden));
  mobile.addEventListener('change', resize);
  resize();
  sidebar.addEventListener('click', event => {
    if (mobile.matches && event.target.closest('a')) setMenu(false);
  });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && mobile.matches && !sidebar.hidden) {
      setMenu(false);
      toggle.focus();
    }
  });

  const form = document.querySelector('.search');
  const input = document.querySelector('#docs-search');
  const results = document.querySelector('#search-results');
  const status = document.querySelector('#search-status');
  let indexPromise;
  let sequence = 0;
  form.hidden = false;
  form.addEventListener('submit', event => event.preventDefault());
  input.addEventListener('input', async () => {
    const request = ++sequence;
    const query = input.value.trim().toLowerCase();
    results.replaceChildren();
    status.textContent = '';
    if (!query) return;
    status.textContent = 'Searching…';
    try {
      indexPromise ||= fetch('/assets/search.json', { credentials: 'omit', referrerPolicy: 'no-referrer' })
        .then(response => { if (!response.ok) throw new Error('Search unavailable'); return response.json(); })
        .catch(error => { indexPromise = undefined; throw error; });
      const entries = await indexPromise;
      if (request !== sequence) return;
      const words = query.split(/\s+/);
      const matches = entries.filter(entry => words.every(word => (entry.title + ' ' + entry.text).toLowerCase().includes(word)))
        .sort((a, b) => Number(b.title.toLowerCase().includes(query)) - Number(a.title.toLowerCase().includes(query)));
      for (const entry of matches.slice(0, 15)) {
        const item = document.createElement('li');
        const link = document.createElement('a');
        link.href = entry.url;
        link.textContent = entry.title;
        item.append(link);
        results.append(item);
      }
      status.textContent = matches.length ? `${matches.length} results${matches.length > 15 ? '; showing the first 15' : ''}.` : 'No results. Try another word.';
    } catch {
      if (request === sequence) status.textContent = 'Search could not load. Try again or browse the menu.';
    }
  });

  const toc = [...document.querySelectorAll('.toc a')];
  const headings = toc.map(link => document.getElementById(decodeURIComponent(link.hash.slice(1)))).filter(Boolean);
  let scheduled = false;
  function highlight() {
    scheduled = false;
    let current = headings[0];
    for (const heading of headings) {
      if (heading.getBoundingClientRect().top <= 120) current = heading;
    }
    for (const link of toc) {
      const active = current && link.hash === '#' + current.id;
      link.classList.toggle('active', Boolean(active));
      if (active) link.setAttribute('aria-current', 'location');
      else link.removeAttribute('aria-current');
    }
  }
  addEventListener('scroll', () => { if (!scheduled) { scheduled = true; requestAnimationFrame(highlight); } }, { passive: true });
  highlight();

  const panel = document.querySelector('#share-panel');
  if (!panel) return;
  function previewShare() {
    // Only the route and allowlisted plain fields are interpreted. Tokens are opaque.
    const match = /^#([a-z][a-z0-9-]*)\/v(\d+)\?([\s\S]*)$/.exec(location.hash);
    panel.hidden = !match;
    if (!match) return;
    const [, kind, version, query] = match;
    const names = { add: 'Contact', join: 'Channel invite', cal: 'Calendar event', gps: 'Location', time: 'Time share', sigt: 'Signal test', rxn: 'Reaction', ack: 'Delivery / read receipt' };
    const knownKind = Object.hasOwn(names, kind);
    document.querySelector('#share-title').textContent = knownKind ? names[kind] : 'Device share';
    const summary = document.querySelector('#share-summary');
    const fields = document.querySelector('#share-fields');
    fields.replaceChildren();
    const field = (label, value) => {
      if (value === null || value === undefined || value === '') return;
      const term = document.createElement('dt');
      const detail = document.createElement('dd');
      term.textContent = label;
      detail.textContent = String(value).slice(0, 512);
      fields.append(term, detail);
    };
    if (version !== '1' || !knownKind) {
      summary.textContent = 'This share format is not supported by this preview. A compatible ezOS device may be able to open it.';
      return;
    }
    if (query.length > 8192 || /%(?![\da-f]{2})/i.test(query)) {
      summary.textContent = 'This share link is malformed or too long to preview.';
      return;
    }
    const params = new URLSearchParams(query);
    const encrypted = kind === 'join' || (kind === 'gps' && params.has('t'));
    summary.textContent = encrypted
      ? 'This share is encrypted for its recipient. Its contents cannot be previewed here.'
      : 'Visible fields are shown below as supplied by the sender. Your device validates the share before using it.';
    if (encrypted) return;
    const number = key => {
      const value = params.get(key);
      return value !== null && /^-?\d+$/.test(value) && Number.isSafeInteger(Number(value)) ? Number(value) : null;
    };
    const timestamp = key => {
      const value = number(key);
      const date = value !== null && value >= 0 ? new Date(value * 1000) : null;
      return date && !Number.isNaN(date.valueOf()) ? date.toISOString().replace('T', ' ').replace('.000Z', ' UTC') : null;
    };
    if (kind === 'add') {
      field('Name', params.get('n'));
      const key = params.get('k');
      field('Public key', /^[a-f\d]{64}$/i.test(key || '') ? key : 'Missing or invalid public key');
    }
    if (kind === 'cal') {
      field('Title', params.get('n'));
      field('Starts', timestamp('ts') || 'Missing or invalid time');
      const duration = number('dur');
      field('Duration', duration !== null && duration > 0 && duration <= 86400 ? `${duration / 60} minutes` : 'Missing or invalid duration');
    }
    if (kind === 'gps' || kind === 'cal') {
      if (kind === 'gps') field('Label', params.get('n'));
      const lat = number('lat'), lon = number('lon');
      if (lat !== null && lon !== null && Math.abs(lat) <= 90000000 && Math.abs(lon) <= 180000000) {
        field('Coordinates', `${lat / 1000000}, ${lon / 1000000}`);
      } else if (kind === 'gps' || params.has('lat') || params.has('lon')) field('Coordinates', 'Missing or invalid coordinates');
    }
    if (kind === 'time') field('Time', timestamp('t') || 'Missing or invalid time');
    if (kind === 'sigt') {
      field('Message', { P: 'Probe', R: 'Reply' }[params.get('k')] || 'Unknown signal-test message');
      field('Nonce', /^[A-Za-z0-9]+$/.test(params.get('n') || '') ? params.get('n') : 'Missing or invalid nonce');
    }
    if (kind === 'rxn') {
      field('Message reference', /^[a-f\d]{8}$/i.test(params.get('h') || '') ? params.get('h') : 'Missing or invalid reference');
      const reaction = number('e');
      field('Reaction index', reaction !== null && reaction >= 1 && reaction <= 255 ? reaction : 'Missing or invalid reaction');
    }
    if (kind === 'ack') {
      // ACK v1 is a plain five-byte base64url payload, not ciphertext.
      const token = params.get('t') || '';
      try {
        if (!/^[A-Za-z0-9_-]{7}$/.test(token)) throw new Error('Invalid receipt');
        const bytes = atob(token.replace(/-/g, '+').replace(/_/g, '/') + '=');
        const receipt = bytes.charCodeAt(4);
        if (bytes.length !== 5 || ![1, 2].includes(receipt)) throw new Error('Invalid receipt');
        field('Message reference', [...bytes.slice(0, 4)].map(ch => ch.charCodeAt(0).toString(16).padStart(2, '0')).join(''));
        field('Receipt', receipt === 1 ? 'Delivered' : 'Read');
      } catch {
        summary.textContent = 'This delivery / read receipt is malformed.';
      }
    }
  }
  addEventListener('hashchange', previewShare);
  previewShare();
})();
