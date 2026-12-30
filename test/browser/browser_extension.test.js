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
const { webcrypto } = require('node:crypto');

const source = fs.readFileSync(path.join(__dirname, '../../browser_extension/background.js'), 'utf8');
const settled = () => new Promise((resolve) => setTimeout(resolve, 20));

// The profile's IndexedDB, as much of it as the extension's marks need;
// [stored] outlives the worker.
function indexedDB(stored) {
  const later = (run) => setImmediate(run);
  const store = {
    get: (key) => {
      const request = {};
      later(() => {
        request.result = stored.get(key);
        request.onsuccess?.();
      });
      return request;
    },
    put: (value, key) => stored.set(key, value),
  };
  return {
    open: () => {
      const request = {};
      later(() => {
        request.result = {
          transaction: () => {
            const tx = { objectStore: () => store };
            later(() => later(() => tx.oncomplete()));
            return tx;
          },
          close() {},
        };
        request.onsuccess();
      });
      return request;
    },
  };
}

// [attached]: the tabs a worker before this one left the debugger on;
// [host]: whether BaoCode is on the computer; [connected], and running;
// [profile]: what its IndexedDB has; [setUp] what is there before it starts.
async function browser({ attached = [], host = true, connected = true, profile = new Map(), setUp } = {}) {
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
  const list = (ids) => (Array.isArray(ids) ? ids : [ids]);
  // As Chrome: a group left with no tab is gone.
  const drop = () => {
    for (const group of [...groups.values()]) {
      if ([...tabs.values()].some((t) => t.groupId === group.id)) continue;
      groups.delete(group.id);
      chrome.tabGroups.onRemoved.emit(group);
    }
  };
  // Each tab as it was when the browser was asked to close it.
  const removed = [];
  const remove = (ids) => {
    for (const id of list(ids)) {
      removed.push(structuredClone(get(tabs, id, 'tab')));
      tabs.delete(id);
      debugged.delete(id);
      chrome.tabs.onRemoved.emit(id, { windowId: 1, isWindowClosing: false });
    }
    drop();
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
        for (const tabId of list(tabIds)) change(get(tabs, tabId, 'tab'), { groupId: id });
        drop();
        return answer(id);
      },
      ungroup: async (ids) => {
        for (const id of list(ids)) change(get(tabs, id, 'tab'), { groupId: -1 });
        drop();
        return answer();
      },
      remove: async (ids) => {
        remove(ids);
        return answer();
      },
    },
    windows: {
      ...hooks(['onCreated', 'onRemoved', 'onFocusChanged', 'onBoundsChanged']),
      create: async ({ tabId }) => answer({ id: 1, tabs: [get(tabs, tabId, 'tab')] }),
      get: async () => answer({ id: 1, tabs: [] }),
      getLastFocused: async () => answer({ id: 1 }),
      remove: async (windowId) => {
        remove([...tabs.values()].filter((t) => t.windowId === windowId).map((t) => t.id));
        return answer();
      },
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
  setUp?.({ tabs, groups });
  // Its waits, seconds long, a fiftieth of that.
  const soon = (run, wait) => setTimeout(run, wait / 50);
  vm.runInNewContext(source, {
    chrome,
    navigator: { userAgent: 'Chrome/159.0.0.0' },
    indexedDB: indexedDB(profile),
    crypto: webcrypto,
    setTimeout: soon,
    clearTimeout,
    console,
  });

  let lastId = 0;
  const it = {
    chrome,
    debugged,
    tabs,
    groups,
    removed,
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

test('the tabs BaoCode closes are told closed alone, out of their group first', async () => {
  const b = await browser();
  const [one, two, three] = [b.open(), b.open(), b.open()];
  for (const tab of [one, two, three]) await b.click(tab);
  await b.ask('cdp', { tabId: one.id, method: 'Network.enable' });
  b.told.length = 0;

  assert.equal((await b.ask('tabs.close', { tabId: one.id })).error, undefined);
  assert.equal((await b.ask('call', { api: 'tabs.remove', args: [two.id] })).error, undefined);
  assert.deepEqual(b.events(), [['closed', one.id], ['closed', two.id]]);
  assert.equal(b.debugged.size, 0);
  // Out of the group before it goes: Chrome keeps no closed "BaoCode" group.
  assert.deepEqual(b.removed.map((t) => t.groupId), [-1, -1]);

  b.told.length = 0;
  assert.equal((await b.ask('call', { api: 'windows.remove', args: [1] })).error, undefined);
  assert.deepEqual(b.events(), [['closed', three.id]]);
  assert.equal(b.removed[2].groupId, -1);
  assert.equal(b.groups.size, 0);
});

test('two BaoCode groups of before become one, their tabs shared all along', async () => {
  let kept;
  const b = await browser({
    setUp: ({ tabs, groups }) => {
      for (const id of [1, 2]) {
        groups.set(id, { id, windowId: 1, title: 'BaoCode', color: 'yellow', collapsed: false });
        tabs.set(id + 10, {
          id: id + 10, windowId: 1, index: id, pinned: false, active: false, groupId: id,
          title: 'A page', url: 'https://example.com/', status: 'complete',
        });
      }
      kept = tabs;
    },
  });
  assert.deepEqual([...kept.values()].map((t) => t.groupId), [1, 1]);
  assert.deepEqual([...b.groups.keys()], [1]);
  assert.deepEqual((await b.ask('tabs.list')).result.map((t) => t.tabId), [11, 12]);
  assert.ok(!b.events().some(([name]) => name === 'unshared'));
});

test('tabs opened at once make one group, and are told shared alone', async () => {
  const b = await browser();
  const made = await Promise.all(
    ['https://example.com/1', 'https://example.com/2'].map((url) => b.ask('tabs.create', { url, active: false })),
  );
  assert.equal(b.groups.size, 1);
  assert.ok(!b.events().some(([name]) => name === 'unshared'));
  for (const { result } of made) {
    assert.ok((await b.ask('cdp', { tabId: result.tabId, method: 'Runtime.enable' })).result);
  }
});

test('the hello says which profile this is: the same mark, a new probe', async () => {
  const profile = new Map();
  const hellos = (b) => b.told.filter((m) => m.type === 'hello');
  const b = await browser({ profile });
  await b.bridge(false);
  await b.bridge(true);
  const after = await browser({ profile }); // A worker after that one.
  const [first, second] = hellos(b);
  const [third] = hellos(after);
  assert.equal(first.profileToken.length, 32);
  assert.deepEqual([second.profileToken, third.profileToken], [first.profileToken, first.profileToken]);
  assert.equal(new Set([first, second, third].map((h) => h.profileProbe)).size, 3);
  assert.ok(first.capabilities.includes('parts'));
});

test('an app from before: no events said to keep, no parts sent, all goes as it did', async () => {
  const b = await browser();
  const tab = b.open();
  await b.click(tab);
  await b.ask('configure', { followOpeners: true });
  assert.ok((await b.ask('cdp', { tabId: tab.id, method: 'Network.enable' })).result);
  b.told.length = 0;
  b.chrome.debugger.onEvent.emit({ tabId: tab.id }, 'Network.dataReceived', {});
  await settled();
  assert.deepEqual(b.told.map((m) => m.method), ['Network.dataReceived']);
});
