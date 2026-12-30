'use strict';
const $ = id => document.getElementById(id);
const store = { get: () => localStorage.getItem('llamaShareToken') || '', set: v => localStorage.setItem('llamaShareToken', v), clear: () => localStorage.removeItem('llamaShareToken') };
let token = '', schema = [], state = null, connect = null, editing = null, testing = null, hf = null, parentPath = null, timer = 0, cardSig = '', quitting = false, active = false;

// Everything from the server is inserted as text, never as HTML.
function el(tag, props, ...kids) {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(props || {})) {
    if (k.startsWith('on')) n.addEventListener(k.slice(2), v);
    else if (k in n) n[k] = v; else n.setAttribute(k, v);
  }
  n.append(...kids.filter(x => x !== null && x !== undefined));
  return n;
}
const size = b => b >= 1e9 ? (b / 1e9).toFixed(1) + ' GB' : (b / 1e6).toFixed(0) + ' MB';

async function api(path, body) {
  const r = await fetch('/api/' + path, {
    method: body === undefined ? 'GET' : 'POST',
    headers: { Authorization: 'Bearer ' + token, ...(body === undefined ? {} : { 'Content-Type': 'application/json' }) },
    body: body === undefined ? undefined : JSON.stringify(body)
  });
  const data = await r.json();
  if (r.status === 401) { logout(token ? data.error : ''); throw Object.assign(new Error(data.error), { signedOut: true }); }
  if (!r.ok) throw new Error(data.error || 'HTTP ' + r.status);
  return data;
}
function fail(text) { $('banner').textContent = text; $('banner').hidden = !text; }
async function run(button, work) {
  if (button) button.disabled = true;
  fail('');
  try { await work(); } catch (e) { fail(e.message); } finally { if (button) button.disabled = false; }
  refresh();
}

function logout(message) {
  clearTimeout(timer); active = false; token = ''; store.clear();
  $('app').hidden = true; $('login').hidden = false; $('loginError').textContent = message || '';
  $('token').focus();
}
async function open() {
  try {
    schema = (await api('schema')).settings;
    connect = await api('connect');
  } catch (e) { if (!e.signedOut) logout('Could not reach the manager: ' + e.message); return; }
  active = true; store.set(token);
  $('login').hidden = true; $('app').hidden = false;
  tab('models'); browse(''); refresh();
}
$('loginForm').addEventListener('submit', e => { e.preventDefault(); token = $('token').value.trim(); $('token').value = ''; open(); });

function tab(name) {
  for (const b of $('tabs').children) { if (b.dataset.tab === name) b.setAttribute('aria-current', 'page'); else b.removeAttribute('aria-current'); }
  for (const t of ['models', 'add', 'connect', 'server']) $('tab-' + t).hidden = t !== name;
  if (name === 'connect') drawConnect();
  if (name === 'server') { fillServer(); loadLog(); }
}
$('tabs').addEventListener('click', e => { if (e.target.dataset.tab) tab(e.target.dataset.tab); });

async function refresh() {
  clearTimeout(timer);
  if (quitting) return;
  try { state = await api('state'); if (quitting) return; draw(); if ($('banner').dataset.lost) { delete $('banner').dataset.lost; fail(''); } }
  catch (e) { if (!active || quitting) return; $('banner').dataset.lost = '1'; fail('No connection to the manager. Retrying.'); }
  timer = setTimeout(refresh, document.hidden ? 10000 : 2000);
}

const stateText = { running: ['Running', 'good'], starting: ['Starting', 'busy'], stopped: ['Stopped', ''], error: ['Not running', 'bad'] };
const modelText = { loaded: ['Loaded', 'good'], loading: ['Loading', 'busy'], unloaded: ['Ready, loads on first request', ''], sleeping: ['Asleep, wakes on request', ''],
  failed: ['Failed to load, see Server > Log', 'bad'], disabled: ['Not offered to clients', ''], offline: ['Server is not running', ''] };

function draw() {
  const s = state.server, [text, cls] = stateText[s.state];
  $('serverState').textContent = text + ' on port ' + s.port; $('serverState').className = 'status ' + cls;
  $('openAccess').hidden = s.secure;
  if (s.state === 'error' && s.error) { $('banner').dataset.srv = '1'; fail(s.error); }
  else if ($('banner').dataset.srv) { delete $('banner').dataset.srv; fail(''); }
  drawJobs();
  const sig = JSON.stringify(state.models);
  if (sig !== cardSig) { cardSig = sig; $('modelList').replaceChildren(...state.models.map(card)); }
  $('noModels').hidden = state.models.length > 0;
  $('serverFacts').replaceChildren(...[
    ['State', text], ['Build', s.build + ' (' + s.backend + ')'], ['Listening on', s.bindAddress + ':' + s.port],
    ['Addresses', s.addresses.join(', ')], ['Download folder', s.modelsDir]
  ].flatMap(([a, b]) => [el('dt', {}, a), el('dd', {}, b)]));
}

const shortNames = { 'ctx-size': 'context', temp: 'temperature', 'top-k': 'top-k', 'top-p': 'top-p', 'min-p': 'min-p', 'repeat-penalty': 'repeat penalty', 'n-predict': 'max tokens', parallel: 'parallel' };
function card(m) {
  const [text, cls] = modelText[m.status] || [m.status, 'busy'];
  const values = m.live || m.settings;
  const facts = Object.keys(values).filter(k => k !== 'load-on-startup').map(k => el('div', {}, el('span', {}, (shortNames[k] || k) + ' '), String(values[k])));
  const busy = m.status === 'loading', live = m.status === 'loaded' || m.status === 'sleeping';
  return el('article', { className: 'model' },
    el('div', { className: 'model-head' }, el('h2', {}, m.id), el('span', { className: 'status ' + cls }, text)),
    el('p', { className: 'path' }, m.path + (m.aliases ? '  |  also called ' + m.aliases : '') + (m.trainedContext ? '  |  supports up to ' + m.trainedContext + ' tokens' : '')),
    facts.length ? el('div', { className: 'facts' }, el('span', {}, m.live ? 'In use now:' : 'Saved:'), ...facts) : null,
    el('div', { className: 'row' },
      el('button', { onclick: () => edit(m) }, 'Settings'),
      live ? el('button', { onclick: e => run(e.target, () => api('models/unload', { id: m.id })) }, 'Unload')
           : el('button', { disabled: busy || !['unloaded', 'failed'].includes(m.status), onclick: e => run(e.target, () => api('models/load', { id: m.id })) }, 'Load'),
      el('button', { disabled: m.status === 'offline' || m.status === 'disabled', onclick: () => test(m) }, 'Try it'),
      el('button', { onclick: e => removeModel(e.target, m) }, 'Remove')));
}
function removeModel(button, m) {
  if (!confirm('Remove ' + m.id + ' from the list?')) return;
  const deleteFile = m.deletable && confirm('Also delete the downloaded file?\n\n' + m.path + '\n\nOK deletes it. Cancel keeps it.');
  run(button, () => api('models/remove', { id: m.id, deleteFile }));
}

const hiddenJobs = new Set();
function drawJobs() {
  const list = state.jobs.filter(j => j.kind === 'download' && !hiddenJobs.has(j.id));
  $('jobs').replaceChildren(...list.map(j => {
    const going = j.state === 'running' || j.state === 'verifying';
    const label = { running: 'Downloading', verifying: 'Checking', finished: 'Added', failed: 'Failed', cancelled: 'Cancelled' }[j.state];
    return el('div', { className: 'job' }, el('span', { className: 'status ' + ({ finished: 'good', failed: 'bad' }[j.state] || 'busy') }, label), j.name,
      going ? el('progress', { max: j.total, value: j.done }) : null,
      going ? size(j.done) + ' of ' + size(j.total) : null, j.error || null,
      going ? el('button', { onclick: e => run(e.target, () => api('jobs/cancel', { id: j.id })) }, 'Cancel')
            : el('button', { onclick: () => { hiddenJobs.add(j.id); drawJobs(); } }, 'Dismiss'));
  }));
  const t = testing && state.jobs.find(j => j.id === testing);
  if (t && t.state !== 'running') {
    testing = null;
    $('testOut').textContent = t.state === 'finished' ? t.result + (t.speed ? '\n\n' + t.speed + ' tokens per second' : '') : t.error;
    $('testForm').querySelector('.primary').disabled = false;
  }
}

// --- settings dialog
function field(def, value) {
  let input;
  if (def.type === 'enum' || def.type === 'bool') {
    const values = def.type === 'bool' ? ['true', 'false'] : def.values;
    input = el('select', {}, el('option', { value: '' }, 'Default'), ...values.map(v => el('option', { value: v }, def.type === 'bool' ? (v === 'true' ? 'Yes' : 'No') : v)));
  } else input = el('input', { inputMode: def.type === 'int' ? 'numeric' : def.type === 'float' ? 'decimal' : 'text', placeholder: 'default' });
  input.value = value || ''; input.dataset.key = def.key;
  return el('label', { className: def.type === 'json' ? 'wide' : '' }, def.label + ' ', input, el('small', {}, def.hint || ''));
}
function edit(m) {
  editing = m.id;
  $('editTitle').textContent = 'Settings for ' + m.id;
  $('editId').value = m.id; $('editAliases').value = m.aliases; $('editMmproj').value = m.mmproj; $('editEnabled').checked = m.enabled; $('editError').textContent = '';
  const groups = {};
  for (const d of schema) (groups[d.group] ||= []).push(field(d, m.settings[d.key]));
  $('editFields').replaceChildren(...Object.entries(groups).flatMap(([g, f]) => [el('h3', {}, g), el('div', { className: 'grid' }, ...f)]));
  $('editor').showModal();
}
$('editCancel').onclick = () => $('editor').close();
$('editForm').addEventListener('submit', async e => {
  e.preventDefault();
  const settings = {};
  for (const i of $('editFields').querySelectorAll('[data-key]')) if (i.value.trim()) settings[i.dataset.key] = i.value.trim();
  const button = $('editForm').querySelector('.primary'); button.disabled = true; $('editError').textContent = '';
  try {
    await api('models/update', { id: editing, newId: $('editId').value.trim(), aliases: $('editAliases').value, mmproj: $('editMmproj').value.trim(), enabled: $('editEnabled').checked, settings });
    $('editor').close(); refresh();
  } catch (err) { $('editError').textContent = err.message; } finally { button.disabled = false; }
});

// --- try it
function test(m) { $('testTitle').textContent = 'Try ' + m.id; $('testOut').textContent = ''; $('testForm').dataset.id = m.id; testing = null; $('testForm').querySelector('.primary').disabled = false; $('tester').showModal(); }
$('testClose').onclick = () => $('tester').close();
$('testForm').addEventListener('submit', async e => {
  e.preventDefault();
  const button = $('testForm').querySelector('.primary'); button.disabled = true; $('testOut').textContent = 'Waiting for the model. The first request also loads it.';
  try { testing = (await api('test', { id: $('testForm').dataset.id, prompt: $('testPrompt').value })).job; refresh(); }
  catch (err) { $('testOut').textContent = err.message; button.disabled = false; }
});

// --- add
$('hfForm').addEventListener('submit', e => {
  e.preventDefault(); $('hfResult').hidden = true;
  run(e.submitter, async () => {
    hf = await api('hf/inspect', { url: $('hfUrl').value });
    $('hfFile').replaceChildren(...hf.models.map(f => el('option', { value: f.path }, f.path + '  (' + size(f.size) + (f.parts > 1 ? ', ' + f.parts + ' parts' : '') + ')')));
    $('hfFile').value = hf.selected;
    $('hfProjectorRow').hidden = !hf.projectors.length;
    $('hfProjector').replaceChildren(el('option', { value: '' }, 'None'), ...hf.projectors.map(f => el('option', { value: f.path }, f.path + '  (' + size(f.size) + ')')));
    if (hf.projectors.length) $('hfProjector').value = hf.projectors[0].path;
    $('hfResult').hidden = false;
  });
});
$('hfDownload').onclick = e => run(e.target, async () => {
  await api('hf/download', { repo: hf.repo, rev: hf.rev, path: $('hfFile').value, mmproj: $('hfProjector').value });
  $('hfResult').hidden = true; $('hfUrl').value = '';
});
async function browse(path) {
  try {
    const d = await api('browse?path=' + encodeURIComponent(path));
    parentPath = d.parent; $('browseUp').disabled = d.parent === null; $('browsePath').textContent = d.path || 'Choose a place on the server';
    const items = [
      ...d.folders.map(f => el('li', {}, el('button', { type: 'button', onclick: () => browse(f.path) }, f.name, el('span', { className: 'status' }, 'Open')))),
      ...d.files.map(f => el('li', {}, el('button', { type: 'button', onclick: () => { $('localPath').value = f.path; $('localPath').focus(); } }, f.name, el('span', { className: 'status good' }, size(f.size) + '  Select'))))
    ];
    $('browseList').replaceChildren(...(items.length ? items : [el('li', { className: 'note' }, 'No folders or .gguf files here.')]));
  } catch (e) { fail(e.message); }
}
$('browseUp').onclick = () => browse(parentPath || '');
$('localForm').addEventListener('submit', e => {
  e.preventDefault();
  run(e.submitter, async () => { await api('models/add', { path: $('localPath').value }); $('localPath').value = ''; tab('models'); });
});

// --- connect
function snippet(text) {
  const button = el('button', { type: 'button', onclick: () => {
    // navigator.clipboard does not exist on plain-http pages, so select and copy.
    const r = document.createRange(); r.selectNodeContents(pre); const s = getSelection(); s.removeAllRanges(); s.addRange(r);
    button.textContent = document.execCommand('copy') ? 'Copied' : 'Press Ctrl+C'; setTimeout(() => { button.textContent = 'Copy'; }, 1500);
  } }, 'Copy');
  const pre = el('pre', {}, text);
  return el('div', {}, pre, button);
}
function drawConnect() {
  const s = state.server;
  // Opened on the server itself: show the address other devices need.
  const local = /^(localhost|127\.)/.test(location.hostname) && s.bindAddress === '0.0.0.0' && s.addresses.length;
  const base = 'http://' + (local ? s.addresses[0] : location.hostname) + ':' + s.port;
  const names = state.models.filter(m => m.enabled).map(m => m.id).join(', ') || 'none yet';
  const p = (...t) => el('p', {}, ...t);
  $('tab-connect').replaceChildren(
    el('div', { className: 'panel' }, el('h2', {}, 'Any OpenAI or Anthropic compatible client'),
      el('dl', {}, el('dt', {}, 'OpenAI base URL'), el('dd', {}, el('code', {}, base + '/v1')), el('dt', {}, 'Anthropic base URL'), el('dd', {}, el('code', {}, base)), el('dt', {}, 'Models on this one port'), el('dd', {}, names)),
      ...(connect.apiKey ? [p('API key'), snippet(connect.apiKey)] : [p('No API key is needed. If a program insists on one, type anything.')]),
      p(el('a', { href: base + '/', target: '_blank', rel: 'noreferrer' }, 'Open the llama.cpp chat page'), connect.apiKey ? ' (enter the API key in its settings).' : '')),
    el('div', { className: 'panel' }, el('h2', {}, 'Alongside Claude'),
      p('Needs Python 3.8 or newer on the device that runs Claude. Save ', el('a', { href: '/llama_share_client.py', download: 'llama_share_client.py' }, 'llama_share_client.py'), ' in a permanent folder, open a terminal there and run:'),
      snippet('python llama_share_client.py setup ' + base + (connect.apiKey ? '' : ' --no-key')),
      p((connect.apiKey ? 'It asks for the API key, then prints' : 'It prints') + ' the commands to add the local models as a tool inside your normal Claude, or to open a separate Claude Code session that runs on a local model. On Mac and Linux, type python3 instead of python.')));
}

// --- server
function fillServer() {
  $('modelsMax').value = state.server.modelsMax; $('memoryMargin').value = state.server.memoryMargin; $('hfToken').value = '';
  $('hfTokenHint').textContent = state.server.hasHfToken ? 'A token is saved. Leave empty to keep it.' : 'Only needed for gated or private models.';
  $('hfTokenClear').hidden = !state.server.hasHfToken;
}
async function loadLog() { try { $('log').textContent = (await api('log')).text || 'The log is empty.'; $('log').scrollTop = 1e9; } catch (e) { fail(e.message); } }
$('logRefresh').onclick = loadLog;
$('tab-server').addEventListener('click', e => { const a = e.target.dataset.server; if (a) run(e.target, () => api('server', { action: a })); });
$('serverForm').addEventListener('submit', e => {
  e.preventDefault();
  const number = id => { const v = $(id).value.trim(); if (!/^\d+$/.test(v)) throw new Error('Enter whole numbers.'); return Number(v); };
  run(e.submitter, async () => {
    const body = { modelsMax: number('modelsMax'), memoryMargin: number('memoryMargin') };
    if ($('hfToken').value.trim()) body.hfToken = $('hfToken').value.trim();
    await api('settings', body); state = await api('state'); fillServer();
  });
});
$('hfTokenClear').onclick = e => run(e.target, async () => { await api('settings', { hfToken: '' }); state = await api('state'); fillServer(); });

$('quit').onclick = async e => {
  const busy = state.jobs.some(j => j.kind === 'download' && (j.state === 'running' || j.state === 'verifying'));
  if (!confirm('Quit llama-share on ' + state.server.host + '?\n\nModels stop for everyone on the network' + (busy ? ' and the current download is cancelled' : '') + '. You can only start it again on the server itself.')) return;
  e.target.disabled = true; quitting = true; clearTimeout(timer); fail('');
  try { await api('shutdown', {}); }
  catch (err) { quitting = false; e.target.disabled = false; if (active) { fail(err.message); refresh(); } return; }
  $('startPath').textContent = state.server.installDir + '\\Start-LlamaShare.cmd';
  $('app').hidden = true; $('stopped').hidden = false;
};

// The installer prints a link that carries the token after '#'. Browsers never send that part.
const fromLink = /^#token=([A-Za-z0-9]+)$/.exec(location.hash);
if (fromLink) history.replaceState(null, '', location.pathname);
token = fromLink ? fromLink[1] : store.get();
// Also tried without a token: a server that runs without security needs none, others show the sign-in.
open();
