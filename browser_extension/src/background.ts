import { chromeStore } from './browser_store.js';
import { cleanUrl } from './capture.js';
import { handleMessage } from './messages.js';
import { ExtensionService, type ExtensionState } from './service.js';

const service = new ExtensionService(chromeStore(), (url, init) => fetch(url, init));

const MENU_PAGE = 'wcc-page';
const MENU_SELECTION = 'wcc-selection';
const MENU_LINK = 'wcc-link';
const ALARM = 'wcc-flush';

async function updateBadge(state?: ExtensionState): Promise<void> {
  const s = state ?? (await service.state());
  let text = '';
  if (s.paired && s.needsPairing) text = '!';
  else if (s.pending > 0) text = String(Math.min(s.pending, 99));
  await chrome.action.setBadgeText({ text });
  await chrome.action.setBadgeBackgroundColor({ color: s.needsPairing ? '#b3261e' : '#5367a5' });
}

async function flushQuietly(): Promise<void> {
  try {
    await service.flush();
  } catch {
    // Offline or unpaired: captures stay queued.
  }
  await updateBadge();
}

function setup(): void {
  void chrome.contextMenus.removeAll().then(() => {
    chrome.contextMenus.create({ id: MENU_PAGE, title: 'Save page to Kept', contexts: ['page'] });
    chrome.contextMenus.create({ id: MENU_SELECTION, title: 'Save selection to Kept', contexts: ['selection'] });
    chrome.contextMenus.create({ id: MENU_LINK, title: 'Save link to Kept', contexts: ['link'] });
  });
  chrome.alarms.create(ALARM, { periodInMinutes: 1, delayInMinutes: 1 });
}

chrome.runtime.onInstalled.addListener(setup);
chrome.runtime.onStartup.addListener(() => {
  setup();
  void flushQuietly();
});

chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === ALARM) void flushQuietly();
});

chrome.contextMenus.onClicked.addListener((info, tab) => {
  void (async () => {
    const pageUrl = cleanUrl(info.pageUrl ?? tab?.url);
    if (info.menuItemId === MENU_SELECTION && info.selectionText) {
      await service.capture({
        preset: 'research',
        title: tab?.title ?? '',
        selection: info.selectionText,
        url: pageUrl,
      });
    } else if (info.menuItemId === MENU_LINK && info.linkUrl) {
      await service.capture({ preset: 'bookmark', title: info.selectionText ?? '', url: info.linkUrl });
    } else if (info.menuItemId === MENU_PAGE) {
      await service.capture({ preset: 'bookmark', title: tab?.title ?? '', url: pageUrl });
    }
    await updateBadge();
  })();
});

chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  void handleMessage(service, message).then(async (reply) => {
    sendResponse(reply);
    if (reply.ok) await updateBadge(reply.state);
  });
  return true; // reply asynchronously
});
