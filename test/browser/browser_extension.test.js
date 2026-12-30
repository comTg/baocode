// node --test test/browser/browser_extension.test.js
//
// browser_extension/background.js in a browser played here: its tabs, its
// tab groups and its debugger, as Chrome's APIs tell of them. BaoCode is the
// other end of the native port.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname, '../../browser_extension/background.js'), 'utf8');
const settled = () => new Promise((resolve) => setTimeout(resolve, 20));

// [attached]: the tabs a worker before this one left the debugger on;
// [host]: whether BaoCode is on the computer; [connected], and running.
async function browser({ attached = [], host = true, connected = true } = {}) {
  const tabs = new Map();
  const groups = new Map();
  const debugged = new Set(attached);
  const told = [];
  const shown = []; // The pages opened, the popup.
  let starts = 0; // Of the host.
  let port;
  let next = 100;

  const hook = () => {
    const listeners = [];
    return {
      addListener: (listener) => listeners.push(listener),
      // As the browser's: after what was asked before it is answered.
      emit: (...args) => {
        const now = structuredClone(args);
        setImmediate(() => listeners.forEach((l) => l(...now)));
      },
    };
  };
  const hooks = (names) => Object.fromEntries(names.map((name) => [name, hook()]));
  // As things are when asked, not when answered.
  const answer = (value) => {
    const now = structuredClone(value);
    return new Promise((resolve) => setImmediate(() => resolve(now)));
  };
  const get = (map, id, what) => {
    if (!map.has(id)) throw new Error(`No ${what} with id: ${id}.`);
    return map.get(id);
  };
  const change = (tab, fields) => {
    Object.assign(tab, fields);
    chrome.tabs.onUpdated.emit(tab.id, fields, tab);
  };

  const chrome = {
    runtime: {
      connectNative: () => {
        starts++;
        port = { onMessage: hook(), onDisconnect: hook(), postMessage: (m) => told.push(structuredClone(m)) };
        if (host) port.onMessage.emit({ type: 'bridge', connected: false });
        else port.onDisconnect.emit();
        return port;
      },
      getManifest: () => ({ version: '1' }),
      ...hooks(['onStartup', 'onInstalled']),
    },
    i18n: { getMessage: (name) => name },
    extension: { isAllowedFileSchemeAccess: async () => true },
    action: {
      setBadgeText() {}, setBadgeBackgroundColor() {}, setTitle() {}, onClicked: hook(),
      setPopup: async ({ popup }) => answer((chrome.action.popup = popup)),
      openPopup: async () => answer(shown.push(chrome.action.popup)),
    },
    alarms: { create() {}, onAlarm: hook() },
    tabs: {
      ...hooks([
        'onCreated', 'onUpdated', 'onActivated', 'onMoved', 'onRemoved', 'onReplaced', 'onAttached', 'onDetached',
        'onZoomChange',
      ]),
      get: async (id) => answer(get(tabs, id, 'tab')),
      create: async ({ url }) => {
        shown.push(url);
        return answer(it.open({ title: '', url: '', pendingUrl: url }));
      },
      query: async ({ groupId, windowId }) =>
        answer(
          [...tabs.values()].filter(
            (t) => (groupId ?? t.groupId) === t.groupId && (windowId ?? t.windowId) === t.windowId,
          ),
        ),
      group: async ({ tabIds, groupId }) => {
        const id = groupId ?? ++next;
        if (!groups.has(id)) groups.set(id, { id, windowId: 1, title: '', color: 'grey', collapsed: false });
        change(get(tabs, tabIds, 'tab'), { groupId: id });
        return answer(id);
      },
      ungroup: async (id) => {
        change(get(tabs, id, 'tab'), { groupId: -1 });
        return answer();
      },
    },
    windows: {
      ...hooks(['onCreated', 'onRemoved', 'onFocusChanged', 'onBoundsChanged']),
      create: async ({ tabId }) => answer({ id: 1, tabs: [get(tabs, tabId, 'tab')] }),
      get: async () => answer({ id: 1, tabs: [] }),
      getLastFocused: async () => answer({ id: 1 }),
    },
    tabGroups: {
      ...hooks(['onUpdated', 'onRemoved']),
      get: async (id) => answer(get(groups, id, 'group')),
      query: async ({ title }) => answer([...groups.values()].filter((g) => g.title === title)),
      update: async (id, fields) => {
        const group = Object.assign(get(groups, id, 'group'), fields);
        chrome.tabGroups.onUpdated.emit(group);
        return answer(group);
      },
    },
    debugger: {
      ...hooks(['onEvent', 'onDetach']),
      attach: async ({ tabId }) => {
        if (debugged.has(tabId)) throw new Error(`Another debugger is already attached to the tab with id: ${tabId}.`);
        debugged.add(tabId);
        return answer();
      },
      detach: async ({ tabId }) => {
        if (!debugged.delete(tabId)) throw new Error(`Debugger is not attached to the tab with id: ${tabId}.`);
        return answer();
      },
      getTargets: async () => answer([...debugged].map((tabId) => ({ tabId, attached: true }))),
      sendCommand: async ({ tabId }, method, params) => {
        if (!debugged.has(tabId)) throw new Error(`Debugger is not attached to the tab with id: ${tabId}.`);
        return answer({ method, params });
      },
    },
  };
  // Its waits, seconds long, a fiftieth of that.
  const soon = (run, wait) => setTimeout(run, wait / 50);
  vm.runInNewContext(source, { chrome, navigator: { userAgent: 'Chrome/159.0.0.0' }, setTimeout: soon, console });

  let lastId = 0;
  const it = {
    chrome,
    debugged,
    told,
    shown,
    starts: () => starts,
    hostGone: () => port.onDisconnect.emit(),
    events: () => told.filter((m) => m.type === 'event').map((m) => [m.event, m.tabId ?? m.tab?.tabId ?? m.name]),
    bridge: async (connected) => {
      port.onMessage.emit({ type: 'bridge', connected });
      await settled();
    },
    receive: (message) => port.onMessage.emit(message),
    ask: async (method, params) => {
      const id = ++lastId;
      port.onMessage.emit({ id, method, params });
      await settled();
      return told.find((m) => m.id === id);
    },
    open: (fields = {}) => {
      const tab = {
        id: ++next, windowId: 1, index: 0, pinned: false, active: true, groupId: -1,
        title: 'A page', url: 'https://example.com/', status: 'complete', ...fields,
      };
      tabs.set(tab.id, tab);
      chrome.tabs.onCreated.emit(tab);
      return tab;
    },
    go: (tab, url) => change(tab, { url }),
    // The toolbar button, clicked with [tab] in front.
    click: async (tab) => {
      chrome.action.onClicked.emit(tab);
      await settled();
    },
  };
  await settled();
  if (host && connected) await it.bridge(true);
  return it;
}

test('BaoCode gone, the debugger lets every tab go; back, it is told once they are', async () => {
  const b = await browser({ attached: [7] });
  assert.equal(b.debugged.size, 0, 'what a worker before this one left on');
  const tab = b.open();
  await b.click(tab);
  assert.deepEqual((await b.ask('cdp', { tabId: tab.id, method: 'Fetch.enable' })).result.method, 'Fetch.enable');
  assert.ok(b.debugged.has(tab.id));

  await b.bridge(false);
  assert.equal(b.debugged.size, 0);

  b.told.length = 0;
  await b.bridge(true);
  assert.equal(b.told[0].type, 'hello');
  assert.ok((await b.ask('cdp', { tabId: tab.id, method: 'Runtime.enable' })).result);
});

test('the first tab shared, its group yet to be named, is told shared alone', async () => {
  const b = await browser();
  const first = b.open();
  await b.click(first);
  assert.deepEqual(b.events(), [['tab', first.id]]);
  const second = b.open();
  await b.click(second);
  assert.deepEqual(b.events(), [['tab', first.id], ['tab', second.id]]);
});

test('its group named otherwise, a tab is no longer shared; named back, it is', async () => {
  const b = await browser();
  const tab = b.open();
  await b.click(tab);
  await b.ask('cdp', { tabId: tab.id, method: 'Network.enable' });
  b.told.length = 0;

  await b.chrome.tabGroups.update(tab.groupId, { title: 'Mine' });
  b.chrome.debugger.onEvent.emit({ tabId: tab.id }, 'Network.requestWillBeSent', {});
  await settled();
  assert.deepEqual(b.events(), [['unshared', tab.id]]);
  assert.equal(b.debugged.size, 0);

  await b.chrome.tabGroups.update(tab.groupId, { title: 'BaoCode' });
  await b.chrome.tabGroups.update(tab.groupId, { color: 'blue' });
  await settled();
  assert.deepEqual(b.events(), [['unshared', tab.id], ['tab', tab.id]]);
});

test('a tab a shared page opens is shared, the user\'s own new tab is not', async () => {
  const b = await browser();
  const tab = b.open();
  await b.click(tab);
  const mine = b.open({ openerTabId: tab.id, url: '', pendingUrl: 'chrome://newtab/' });
  const link = b.open({ openerTabId: tab.id, url: '', pendingUrl: 'https://example.com/next' });
  const blank = b.open({ openerTabId: tab.id, url: '' });
  await settled();
  assert.equal(mine.groupId, -1);
  assert.equal(link.groupId, tab.groupId);
  assert.equal(blank.groupId, tab.groupId);
});

test('the line round the tabs shared: a window made of another, one shared before', async () => {
  const b = await browser();
  const other = b.open();
  const made = await b.ask('call', { api: 'windows.create', args: [{ tabId: other.id }] });
  assert.match(made.error, /is not shared/);
  assert.equal(other.groupId, -1);

  const tab = b.open();
  await b.click(tab);
  await b.ask('subscribe', { events: ['tabs.onUpdated', 'tabs.onRemoved'] });
  b.told.length = 0;
  b.go(tab, 'https://example.com/shared');
  await settled();
  assert.ok(JSON.stringify(b.told).includes('/shared'));

  await b.click(tab);
  b.told.length = 0;
  b.go(tab, 'https://example.com/private');
  await settled();
  assert.deepEqual(b.told, []);
});

test('a message in parts is one', async () => {
  const b = await browser();
  const tab = b.open();
  await b.click(tab);
  const body = '\u4f60"\\\u{1f600}'.repeat(50);
  const text = JSON.stringify({
    id: 'big', method: 'cdp', params: { tabId: tab.id, method: 'Fetch.fulfillRequest', params: { body } },
  });
  for (let at = 0; at < text.length; at += 7) {
    b.receive({ type: 'part', text: text.slice(at, at + 7), last: at + 7 >= text.length });
  }
  await settled();
  assert.equal(b.told.find((m) => m.id === 'big').result.params.body, body);

  // One BaoCode went in the middle of: nothing of it in the next.
  b.receive({ type: 'part', text: '{"id": "half', last: false });
  await b.bridge(false);
  await b.bridge(true);
  b.receive({ type: 'part', text: '{"id": "whole", "method": "tabs.list"}', last: true });
  await settled();
  assert.equal(b.told.find((m) => m.id === 'whole').result.length, 1);
});

test('the host gone, it is started again soon, twice; the alarm after', async () => {
  const b = await browser();
  assert.equal(b.starts(), 1);
  for (const starts of [2, 3, 3]) {
    b.hostGone();
    await new Promise((resolve) => setTimeout(resolve, 150));
    assert.equal(b.starts(), starts);
  }
  b.chrome.alarms.onAlarm.emit();
  await settled();
  assert.equal(b.starts(), 4);

  // Not on the computer: the alarm alone looks again.
  const none = await browser({ host: false });
  await new Promise((resolve) => setTimeout(resolve, 150));
  assert.equal(none.starts(), 1);
});

test('the button without BaoCode: says to open it, or how to get it', async () => {
  const closed = await browser({ connected: false });
  await closed.click(closed.open());
  for (let i = 0; i < 50 && !closed.shown.length; i++) await settled();
  await settled();
  assert.deepEqual(closed.shown, ['popup.html']);
  assert.equal(closed.chrome.action.popup, '', 'the next click is the button\'s again');

  const none = await browser({ host: false });
  await none.click(none.open());
  assert.deepEqual(none.shown, ['https://baocode.dev/download#browser']);
});

test('the events BaoCode has no use for stay here, till it is another', async () => {
  const b = await browser();
  const tab = b.open();
  await b.click(tab);
  await b.ask('cdp', { tabId: tab.id, method: 'Network.enable' });
  const methods = async () => {
    b.told.length = 0;
    for (const method of ['Network.dataReceived', 'Network.loadingFinished']) {
      b.chrome.debugger.onEvent.emit({ tabId: tab.id }, method, {});
    }
    await settled();
    return b.told.map((m) => m.method);
  };
  assert.deepEqual(await methods(), ['Network.dataReceived', 'Network.loadingFinished']);
  await b.ask('configure', { ignore: ['Network.dataReceived'] });
  assert.deepEqual(await methods(), ['Network.loadingFinished']);

  await b.bridge(false);
  await b.bridge(true);
  await b.ask('cdp', { tabId: tab.id, method: 'Network.enable' });
  assert.equal((await methods()).length, 2);
});

test('a new tab, its page yet to come, is told by where it goes', async () => {
  const b = await browser();
  const made = await b.ask('tabs.create', { url: 'https://example.com/new' });
  assert.equal(made.result.url, 'https://example.com/new');
});
